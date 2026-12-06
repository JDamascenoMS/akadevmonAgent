// Playwright smoke test for an unattended Dev Box run.
// Usage: AkadevmonSmoke <outDir> <https url>
//        AkadevmonSmoke install <browser>   (Playwright's own installer)
// AKADEVMON_CHANNEL: msedge (default, the box's Edge; needs a user session) or
// chromium (Playwright's bundled Chromium; also works as SYSTEM).
// AKADEVMON_HEADLESS=1 runs headless; otherwise the browser is headed.
// Writes pw-page.png, pw-video.webm, pw-trace.zip and pw-result.json to outDir.
using System.Diagnostics;
using System.Text.Json;
using Microsoft.Playwright;

if (args.Length > 0 && args[0] == "install")
{
    return Microsoft.Playwright.Program.Main(args);
}
var browserName = Environment.GetEnvironmentVariable("AKADEVMON_CHANNEL") ?? "msedge";
if (browserName != "msedge" && browserName != "chromium")
{
    Console.Error.WriteLine("AKADEVMON_CHANNEL must be msedge or chromium.");
    return 2;
}
var headless = Environment.GetEnvironmentVariable("AKADEVMON_HEADLESS") == "1";
if (args.Length != 2)
{
    Console.Error.WriteLine("usage: AkadevmonSmoke <outDir> <https url>");
    return 2;
}

var outDir = Path.GetFullPath(args[0]);
var url = args[1];
if (!Uri.TryCreate(url, UriKind.Absolute, out var uri) || uri.Scheme != Uri.UriSchemeHttps)
{
    Console.Error.WriteLine("The URL must be an absolute https URL.");
    return 2;
}

Directory.CreateDirectory(outDir);
var watch = Stopwatch.StartNew();
var result = new Dictionary<string, object?>
{
    ["url"] = url,
    ["headed"] = !headless,
    ["browser"] = browserName,
    ["channel"] = browserName == "msedge" ? "msedge" : null,
    ["user"] = Environment.UserName,
};
var exitCode = 1;
var videoDir = Path.Combine(outDir, "video-tmp");

try
{
    // Video recording needs Playwright's ffmpeg. Edge comes from the box; Chromium
    // must have been installed with "AkadevmonSmoke install chromium".
    result["ffmpegInstallExitCode"] = Microsoft.Playwright.Program.Main(new[] { "install", "ffmpeg" });

    using var playwright = await Playwright.CreateAsync();
    await using var browser = await playwright.Chromium.LaunchAsync(new BrowserTypeLaunchOptions
    {
        // Edge exits with code 1002 when started as SYSTEM; use chromium there.
        Channel = browserName == "msedge" ? "msedge" : null,
        Headless = headless,
    });
    result["browserVersion"] = browser.Version;

    var context = await browser.NewContextAsync(new BrowserNewContextOptions
    {
        ViewportSize = new ViewportSize { Width = 1280, Height = 720 },
        RecordVideoDir = videoDir,
        RecordVideoSize = new RecordVideoSize { Width = 1280, Height = 720 },
    });
    await context.Tracing.StartAsync(new TracingStartOptions { Screenshots = true, Snapshots = true });

    var page = await context.NewPageAsync();
    var response = await page.GotoAsync(url, new PageGotoOptions { WaitUntil = WaitUntilState.Load, Timeout = 60000 });
    await page.WaitForTimeoutAsync(2000);
    result["status"] = response?.Status;
    result["title"] = await page.TitleAsync();

    await page.ScreenshotAsync(new PageScreenshotOptions { Path = Path.Combine(outDir, "pw-page.png") });
    await context.Tracing.StopAsync(new TracingStopOptions { Path = Path.Combine(outDir, "pw-trace.zip") });

    var video = page.Video;
    await context.CloseAsync();
    if (video is not null)
    {
        await video.SaveAsAsync(Path.Combine(outDir, "pw-video.webm"));
        await video.DeleteAsync();
        result["video"] = "pw-video.webm";
    }

    exitCode = response is { Ok: true } ? 0 : 1;
}
catch (Exception ex)
{
    result["error"] = ex.GetType().Name + ": " + ex.Message;
    exitCode = 1;
}
finally
{
    if (Directory.Exists(videoDir))
    {
        try { Directory.Delete(videoDir, true); } catch (IOException) { }
    }
}

result["exitCode"] = exitCode;
result["seconds"] = Math.Round(watch.Elapsed.TotalSeconds, 1);
File.WriteAllText(
    Path.Combine(outDir, "pw-result.json"),
    JsonSerializer.Serialize(result, new JsonSerializerOptions { WriteIndented = true }));
Console.WriteLine($"PLAYWRIGHT exit={exitCode} status={result.GetValueOrDefault("status")} seconds={result["seconds"]}");
return exitCode;
