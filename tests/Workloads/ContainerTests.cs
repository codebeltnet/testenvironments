using System;
using System.Globalization;
using System.Runtime.InteropServices;
using Xunit;

public class ContainerTests
{
    [Theory]
    [InlineData("da-DK", "1.234,50")]
    [InlineData("en-US", "1,234.50")]
    public void CulturesFormatParseAndCompare(string name, string formatted)
    {
        var culture = CultureInfo.GetCultureInfo(name);
        Assert.Equal(formatted, 1234.5m.ToString("N2", culture));
        Assert.Equal(1234.5m, decimal.Parse(formatted, culture));
        var comparison = culture.CompareInfo.Compare("æ", "z");
        Assert.True(name == "da-DK" ? comparison > 0 : comparison < 0);
    }

    [Fact]
    public void TimeZoneAndProcessArchitectureMatch()
    {
        var zone = TimeZoneInfo.FindSystemTimeZoneById("Europe/Copenhagen");
        Assert.Equal(TimeSpan.FromHours(1), zone.GetUtcOffset(new DateTime(2026, 1, 15)));
        Assert.Equal(TimeSpan.FromHours(2), zone.GetUtcOffset(new DateTime(2026, 7, 15)));
        Assert.Equal(Environment.GetEnvironmentVariable("FIXTURE_ARCH"),
            RuntimeInformation.ProcessArchitecture.ToString(), ignoreCase: true);
    }
}
