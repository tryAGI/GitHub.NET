using System.Text.Json;
using tryAGI.GitHub;
using tryAGI.GitHub.JsonConverters;

namespace GitHub.IntegrationTests;

[TestClass]
public sealed class ModelSerializationTests
{
    [TestMethod]
    public void SecurityAdvisoryEcosystems_PreservesWireName()
    {
        var options = new JsonSerializerOptions { Converters = { new SecurityAdvisoryEcosystemsJsonConverter() } };
        var wire = JsonSerializer.Serialize(SecurityAdvisoryEcosystems.Go, options);
        Assert.AreEqual("\"go\"", wire);
        Assert.AreEqual(SecurityAdvisoryEcosystems.Go, JsonSerializer.Deserialize<SecurityAdvisoryEcosystems>(wire, options));
    }
}
