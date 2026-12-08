using CensusGeocoder;
using Headhunter.API.Telemetry;
using Headhunter.Database;
using Microsoft.AspNetCore.RateLimiting;
using Microsoft.EntityFrameworkCore;
using Serilog;

namespace Headhunter.API;

public class Program
{
    public static async Task<int> Main(string[] args)
    {
        Log.Logger = LoggingExtensions.CreateBootstrapLogger();

        try
        {
            var builder = WebApplication.CreateBuilder(args);

            var telemetry = TelemetryOptions.FromConfiguration(builder.Configuration, builder.Environment, TelemetryOptions.ServiceVersionOf(typeof(Program).Assembly));
            builder.AddSerilogLogging(telemetry);
            builder.Services.AddMetricsAndTracing(telemetry, builder.Configuration);

            // Add services to the container.

            builder.Services.AddControllers();
            builder.Services.Configure<AreaOptions>(builder.Configuration.GetSection("Area"));
            builder.Services.Configure<RelativesOptions>(builder.Configuration.GetSection("Relatives"));
            builder.Services.Configure<WalkOptions>(builder.Configuration.GetSection("Walk"));
            builder.Services.Configure<ExportOptions>(builder.Configuration.GetSection("Export"));
            builder.Services.Configure<SearchOptions>(builder.Configuration.GetSection("Search"));
            // The globe's cluster grids (ApiController.Area), counted in entries.
            builder.Services.AddMemoryCache(o => o.SizeLimit = 500);
            // Learn more about configuring OpenAPI at https://aka.ms/aspnet/openapi
            // 3.1, not .NET 11's default of 3.2: the Swagger UI NSwag bundles renders 3.0 and 3.1 only.
            builder.Services.AddOpenApi(o => o.OpenApiVersion = Microsoft.OpenApi.OpenApiSpecVersion.OpenApi3_1);

            builder.Services.AddDbContextFactory<HeadhunterContext>(options =>
            {
                options.UseHeadhunterDatabase(builder.Configuration);
            });
            builder.Services.AddHttpClient();
            // The US Census Bureau's free geocoder, no API key: NotOnMap's "Retry geocoding" (ApiController).
            builder.Services.RegisterGeocodingService();
            // RetryGeocode has no login to key a limit off, so this is one shared bucket for every caller, not
            // per-IP: the goal is capping total load on the Census geocoder, not being fair between callers.
            var retryGeocodeRateLimit = builder.Configuration.GetSection("RetryGeocodeRateLimit").Get<RetryGeocodeRateLimitOptions>()
                ?? new RetryGeocodeRateLimitOptions();
            builder.Services.AddRateLimiter(options =>
            {
                options.RejectionStatusCode = StatusCodes.Status429TooManyRequests;
                options.AddFixedWindowLimiter(RetryGeocodeRateLimitOptions.PolicyName, limiterOptions =>
                {
                    limiterOptions.PermitLimit = retryGeocodeRateLimit.PermitLimit;
                    limiterOptions.Window = retryGeocodeRateLimit.Window;
                    limiterOptions.QueueLimit = 0;
                });
            });
            // Map tiles (Tiles/): OpenStreetMap's tile policy wants an identifying User-Agent.
            builder.Services.AddHttpClient(Tiles.TilesController.HttpClientName, client =>
            {
                client.DefaultRequestHeaders.UserAgent.ParseAdd("Headhunter/1.0 (+https://github.com/NoahSurprenant/Headhunter)");
                client.Timeout = TimeSpan.FromSeconds(20);
            });
            builder.Services.AddAppHealthChecks(builder.Configuration);
            (await builder.Services.ConfigureAppForwardedHeadersAsync(builder.Configuration)).LogTo(Log.Logger);

            var app = builder.Build();

            // Forwarded headers first: everything after sees the real client address and scheme.
            app.UseForwardedHeaders();
            app.UseRequestTelemetry();

            // Configure the HTTP request pipeline.
            if (app.Environment.IsDevelopment())
            {
                app.MapOpenApi();
                app.UseSwaggerUi(options =>
                {
                    options.DocumentPath = "openapi/v1.json";
                });
            }

            app.UseRouting();
            app.UseHttpsRedirection();

            if (app.Environment.IsDevelopment() is false)
            {
                app.UseStaticFiles();
            }

            app.UseAuthorization();
            app.UseRateLimiter();

            app.MapAppHealthChecks();
            app.MapControllers();

            if (app.Environment.IsDevelopment() is false)
            {
                app.MapFallbackToFile("index.html");
            }

            await app.RunAsync();
        }
        // HostAbortedException is how tooling (dotnet ef, WebApplicationFactory) stops the app
        // right after building the host; it isn't a crash, so let it through unlogged.
        catch (Exception ex) when (ex is not HostAbortedException)
        {
            Log.Logger.ForContext<Program>().Fatal(ex, "Fatal error");
            return 1;
        }
        finally
        {
            await Log.CloseAndFlushAsync();
        }
        return 0;
    }
}
