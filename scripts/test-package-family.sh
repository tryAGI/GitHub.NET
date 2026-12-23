#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
spec="$repo_root/src/libs/GitHub/openapi.yaml"
version=${GITHUB_FAMILY_VERSION:-0.11.0-canary.1}

if [[ -n ${GITHUB_FAMILY_ROOT:-} ]]; then
  packages_root=$(cd "$GITHUB_FAMILY_ROOT" && pwd)
  scratch=$(dirname "$packages_root")
else
  scratch=$(mktemp -d "${RUNNER_TEMP:-/tmp}/github-package-family.XXXXXX")
  packages_root="$scratch/GeneratedPackages"
  "${AUTOSDK_CLI:-autosdk}" generate "$spec" \
    --namespace tryAGI.GitHub \
    --clientClassName GitHubClient \
    --targetFramework net8.0 \
    --output "$scratch" \
    --split-by-tags \
    --package-id tryAGI.GitHub \
    --exclude-deprecated-operations \
    --generate-http-exception-hierarchy \
    --generate-pageable-helpers \
    --generate-retry-handler \
    --use-system-net-http-json \
    --clean-stale-files
fi

solution="$packages_root/tryAGI.GitHub.slnx"
manifest="$packages_root/autosdk-packages.json"
issues="$packages_root/tryAGI.GitHub.Issues"
test -f "$solution"
test -f "$manifest"
test -d "$issues"
python3 "$repo_root/scripts/partition-core-json.py" "$packages_root"

# Generated projects live outside src/libs, so carry the repository's package
# identity, signing and resource metadata into their common MSBuild parent.
cp "$repo_root/README.md" "$scratch/README.md"
cp "$repo_root/assets/nuget_icon.png" "$scratch/nuget_icon.png"
cp "$repo_root/src/key.snk" "$scratch/key.snk"
cat > "$scratch/Directory.Build.props" <<'EOF'
<Project>
  <PropertyGroup>
    <LangVersion>preview</LangVersion>
    <Nullable>enable</Nullable>
    <ImplicitUsings>enable</ImplicitUsings>
    <SignAssembly>true</SignAssembly>
    <AssemblyOriginatorKeyFile>$(MSBuildThisFileDirectory)key.snk</AssemblyOriginatorKeyFile>
    <Authors>HavenDV</Authors>
    <PackageLicenseExpression>MIT</PackageLicenseExpression>
    <PackageIcon>nuget_icon.png</PackageIcon>
    <PackageReadmeFile>README.md</PackageReadmeFile>
    <RepositoryUrl>https://github.com/tryAGI/GitHub.NET</RepositoryUrl>
    <RepositoryType>git</RepositoryType>
    <PackageTags>api;client;sdk;dotnet;openapi;generated;github;rest;tryagi</PackageTags>
    <EnableNETAnalyzers>false</EnableNETAnalyzers>
    <RunAnalyzersDuringBuild>false</RunAnalyzersDuringBuild>
    <GenerateDocumentationFile>false</GenerateDocumentationFile>
    <DebugType>none</DebugType>
    <DebugSymbols>false</DebugSymbols>
  </PropertyGroup>
  <ItemGroup>
    <None Include="$(MSBuildThisFileDirectory)README.md" Pack="true" PackagePath="/" />
    <None Include="$(MSBuildThisFileDirectory)nuget_icon.png" Pack="true" PackagePath="/" />
  </ItemGroup>
</Project>
EOF

# This hand-written extension is part of the existing aggregate package API.
# The Issues package owns its methods and references Core for shared types.
cp "$repo_root/src/libs/GitHub/GitHubIssueExtensions.cs" "$issues/GitHubIssueExtensions.cs"

dotnet restore "$solution" --disable-parallel --maxcpucount:1 \
  -p:Version="$version"

dotnet build "$solution" --no-restore --configuration Release --maxcpucount:1 \
  -p:Version="$version" \
  -p:ProduceReferenceAssembly=false \
  -p:UseSharedCompilation=false

if [[ -n ${GITHUB_FAMILY_FEED:-} ]]; then
  feed=$GITHUB_FAMILY_FEED
  mkdir -p "$feed"
else
  feed=$(mktemp -d "${RUNNER_TEMP:-/tmp}/github-package-feed.XXXXXX")
fi
dotnet pack "$solution" --no-build --configuration Release --maxcpucount:1 \
  -p:Version="$version" \
  -p:ProduceReferenceAssembly=false \
  -p:EnablePackageValidation=true \
  -o "$feed"

python3 - "$manifest" "$feed" "$version" <<'PY'
import json
from pathlib import Path
import sys

manifest = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
feed = Path(sys.argv[2])
version = sys.argv[3]
expected = {entry["packageId"] for entry in manifest["packages"]}
actual = {path.name.removesuffix(f".{version}.nupkg") for path in feed.glob("*.nupkg")}
if expected != actual:
    raise SystemExit(f"Package mismatch: missing={sorted(expected - actual)}, extra={sorted(actual - expected)}")
print(f"Packed {len(actual)} packages from {len(expected)} manifest entries")
PY

for package in tryAGI.GitHub.Issues tryAGI.GitHub; do
  consumer=$(mktemp -d "${RUNNER_TEMP:-/tmp}/github-package-consumer.XXXXXX")
  cat > "$consumer/Consumer.csproj" <<EOF
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>enable</ImplicitUsings>
  </PropertyGroup>
  <ItemGroup>
    <PackageReference Include="$package" Version="$version" />
    <None Update="original-enum-routes.txt" CopyToOutputDirectory="Always" />
  </ItemGroup>
</Project>
EOF
  if [[ $package == tryAGI.GitHub.Issues ]]; then
    cp "$scratch/original-enum-routes.txt" "$consumer/original-enum-routes.txt"
    cat > "$consumer/Program.cs" <<'EOF'
using tryAGI.GitHub;
using System.Text.Json;
using System.Text.Json.Serialization;
using var client = new IssuesClient();
var core = typeof(SourceGenerationContext).Assembly;
var options = new JsonSerializerOptions { TypeInfoResolver = SourceGenerationContext.TypeInfoResolver };
SourceGenerationContext.AddConverters(options);
var factory = options.Converters.OfType<JsonConverterFactory>()
    .Single(c => c.GetType().Name == "LazyEnumJsonConverterFactory");
var methods = factory.GetType().GetMethods(System.Reflection.BindingFlags.Public |
    System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.DeclaredOnly |
    System.Reflection.BindingFlags.Static | System.Reflection.BindingFlags.Instance);
var largest = methods.Max(m => m.GetMethodBody()?.GetILAsByteArray()?.Length ?? 0);
if (largest is 0 or > 8192) throw new Exception($"Unexpected enum factory method size: {largest}");
Console.WriteLine($"Largest enum factory method: {largest} IL bytes");
if (factory.CanConvert(typeof(string)) || factory.CanConvert(typeof(DayOfWeek?)))
    throw new Exception("Unexpected enum converter claim");
var wire = JsonSerializer.Serialize<SecurityAdvisoryEcosystems?>(SecurityAdvisoryEcosystems.Go, options);
if (wire != "\"go\"" || JsonSerializer.Deserialize<SecurityAdvisoryEcosystems>(wire, options) != SecurityAdvisoryEcosystems.Go ||
    JsonSerializer.Deserialize<SecurityAdvisoryEcosystems?>("null", options) is not null)
    throw new Exception("Enum wire format changed");
var registrations = File.ReadAllLines(Path.Combine(AppContext.BaseDirectory, "original-enum-routes.txt"))
    .Select(line => line.Split(' ')).ToDictionary(pair => pair[0], pair => pair[1]);
var count = 0;
foreach (var type in core.GetTypes().Where(t => t.IsEnum && t.IsPublic))
{
    foreach (var candidate in new[] { type, typeof(Nullable<>).MakeGenericType(type) })
    {
        var key = type.FullName + (candidate == type ? "" : "?");
        if (!registrations.Remove(key, out var expected))
        {
            if (factory.CanConvert(candidate)) throw new Exception($"Unexpected registration for {candidate}");
            continue;
        }
        if (!factory.CanConvert(candidate) || factory.CreateConverter(candidate, options)?.GetType().FullName != expected ||
            SourceGenerationContext.TypeInfoResolver.GetTypeInfo(candidate, options)?.Type != candidate)
            throw new Exception($"Incorrect enum dispatch for {candidate}");
        count++;
    }
}
if (count == 0 || registrations.Count != 0)
    throw new Exception($"Incomplete enum coverage: {registrations.Count} untested registrations");
Console.WriteLine($"Verified {count} enum registrations");
var requestOptions = GitHubRequestOptions.CreateAuthenticated("test-token");
Console.WriteLine($"{client.GetType().Name}: {requestOptions.Headers.Count}");
EOF
  else
    cat > "$consumer/Program.cs" <<'EOF'
using tryAGI.GitHub;
using var client = new GitHubClient();
Console.WriteLine(client.Issues.GetType().Name);
EOF
  fi
  cat > "$consumer/NuGet.Config" <<EOF
<configuration>
  <packageSources>
    <clear />
    <add key="family" value="$feed" />
    <add key="nuget.org" value="https://api.nuget.org/v3/index.json" />
  </packageSources>
  <packageSourceMapping>
    <packageSource key="family"><package pattern="tryAGI.GitHub*" /></packageSource>
    <packageSource key="nuget.org"><package pattern="*" /></packageSource>
  </packageSourceMapping>
</configuration>
EOF
  NUGET_PACKAGES="$consumer/packages" dotnet restore "$consumer/Consumer.csproj" --configfile "$consumer/NuGet.Config"
  NUGET_PACKAGES="$consumer/packages" dotnet run --project "$consumer/Consumer.csproj" --no-restore
done
