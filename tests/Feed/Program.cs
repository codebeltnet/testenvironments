using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;

if (args is ["trust", var certificatePath])
{
    using var root = X509CertificateLoader.LoadCertificateFromFile(certificatePath);
    using var store = new X509Store(StoreName.Root, StoreLocation.CurrentUser);
    store.Open(OpenFlags.ReadWrite);
    store.Add(root);
    return;
}

var bundle = Environment.GetEnvironmentVariable("FIXTURE_CA")!;
var package = Environment.GetEnvironmentVariable("FIXTURE_PACKAGE")!;
var password = Environment.GetEnvironmentVariable("FIXTURE_PASSWORD")!;
const string address = "https://127.0.0.1:18443";
const string packageName = "codebelt.testenvironments.fixture";

var now = DateTimeOffset.UtcNow;
using var caKey = RSA.Create(2048);
var caRequest = new CertificateRequest($"CN=Test Environments Fixture CA {Guid.NewGuid():N}", caKey, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
caRequest.CertificateExtensions.Add(new X509BasicConstraintsExtension(true, false, 0, true));
caRequest.CertificateExtensions.Add(new X509KeyUsageExtension(X509KeyUsageFlags.KeyCertSign, true));
using var ca = caRequest.CreateSelfSigned(now.AddMinutes(-5), now.AddHours(1));

using var key = RSA.Create(2048);
var request = new CertificateRequest("CN=127.0.0.1", key, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
var san = new SubjectAlternativeNameBuilder();
san.AddIpAddress(System.Net.IPAddress.Loopback);
request.CertificateExtensions.Add(san.Build());
request.CertificateExtensions.Add(new X509BasicConstraintsExtension(false, false, 0, true));
request.CertificateExtensions.Add(new X509EnhancedKeyUsageExtension(new OidCollection { new("1.3.6.1.5.5.7.3.1") }, false));
using var publicCertificate = request.Create(ca, now.AddMinutes(-1), now.AddMinutes(30), RandomNumberGenerator.GetBytes(16));
using var certificate = publicCertificate.CopyWithPrivateKey(key);
File.WriteAllText(bundle, ca.ExportCertificatePem() + "\n");

var builder = WebApplication.CreateBuilder(args);
builder.WebHost.ConfigureKestrel(server => server.Listen(System.Net.IPAddress.Loopback, 18443,
    endpoint => endpoint.UseHttps(certificate)));
var app = builder.Build();
var expectedAuthorization = "Basic " + Convert.ToBase64String(Encoding.UTF8.GetBytes("fixture:" + password));
app.Use(async (context, next) =>
{
    if (context.Request.Path == "/health" || context.Request.Headers.Authorization == expectedAuthorization)
    {
        await next(context);
        return;
    }

    context.Response.Headers.WWWAuthenticate = "Basic realm=\"test-environments\"";
    context.Response.StatusCode = 401;
});
app.MapGet("/health", () => "ready");
app.MapGet("/v3/index.json", () => Results.Json(new
{
    version = "3.0.0",
    resources = new[] { new Dictionary<string, string> { ["@id"] = address + "/flat/", ["@type"] = "PackageBaseAddress/3.0.0" } }
}));
app.MapGet($"/flat/{packageName}/index.json", () => new { versions = new[] { "1.2.3" } });
app.MapGet($"/flat/{packageName}/1.2.3/{packageName}.1.2.3.nupkg", () => Results.File(package));
app.Run();
