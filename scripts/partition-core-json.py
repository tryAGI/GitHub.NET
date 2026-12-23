"""Partition the pinned AutoSDK family's generated Core metadata before compilation."""
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

PREFIX = "global::tryAGI.GitHub."
SERIALIZATION = "global::System.Text.Json.Serialization."
BUCKETS = 128
GROUP = 4
MARKER = "// GitHub.Core partitioned enum metadata"


def bucket(name):
    # Match unchecked uint arithmetic in the generated router. Only ASCII
    # identifiers are accepted below. Hash collisions still require type identity.
    value = 0
    for c in name:
        value = (value * 31 + ord(c)) & 0xffffffff
    return value % BUCKETS


def partition(source, oracle):
    if MARKER in source:
        return source
    start = source.index("        private sealed class LazyEnumJsonConverterFactory")
    end = source.index("        private sealed class LazyChunkResolver", start)
    factory = source[start:end]
    can, create = factory.split("public override global::System.Text.Json.Serialization.JsonConverter CreateConverter(")
    types = re.findall(r"typeToConvert == typeof\(([^)]+)\)", can)
    pairs = re.findall(r"if \(typeToConvert == typeof\(([^)]+)\)\)\s*\{\s*return new ([\w:.]+)\(\);\s*\}", create)
    if (not pairs or types != [t for t, _ in pairs] or len(set(types)) != len(types)
            or len(pairs) != create.count("return new ") or can.count("typeof(") != len(types)):
        raise ValueError("Unrecognized or inconsistent enum converter table")

    # Test the original registration contract independently of the emitted buckets.
    # AutoSDK also emits converter classes for types absent from this factory.
    oracle.write_text("".join(f"{t.removeprefix('global::')} {cv.removeprefix('global::')}\n"
                              for t, cv in pairs), encoding="utf-8")
    roots = re.compile(r"^    \[global::System.Text.Json.Serialization.JsonSerializable\(typeof\(([^)]+)\).*\]\n", re.M)
    counts = Counter(roots.findall(source))
    size = source.count("internal sealed partial class SourceGenerationContextChunk")
    shards = defaultdict(list)
    destinations = {}
    for t, converter in pairs:
        name = t.removeprefix(PREFIX).rstrip("?")
        if not t.startswith(PREFIX) or not re.fullmatch("[A-Za-z_][A-Za-z_0-9]*", name) or counts[t] not in (1, size):
            raise ValueError(f"Unexpected enum metadata for {t}")
        index = bucket(name)
        shards[index].append((t, converter))
        destinations[t] = size + index // GROUP
    if max(map(len, shards.values())) > 96:
        raise ValueError("Converter bucket exceeds the reviewed method budget")

    attributes = defaultdict(list)

    def move(match):
        t = match[1]
        if t not in destinations:
            return match[0]
        group = attributes[destinations[t]]
        if match[0] not in group:
            group.append(match[0])
        # Keep shared roots in every original context.
        return match[0] if counts[t] > 1 else ""

    prefix = roots.sub(move, source[:start])
    context = "SourceGenerationContextChunk"
    declarations, constructors, calls, methods = [], [], [], []
    total = size + BUCKETS // GROUP
    for i in range(size, total):
        if not 0 < len(attributes[i]) <= 256:
            raise ValueError(f"Unexpected enum context size for {i}")
        declarations.append(f"""    [{SERIALIZATION}JsonSourceGenerationOptions(
        DefaultIgnoreCondition = {SERIALIZATION}JsonIgnoreCondition.WhenWritingNull)]
{''.join(attributes[i])}    internal sealed partial class {context}{i} : {SERIALIZATION}JsonSerializerContext
    {{
    }}
""")
        constructors.append(f"                    {i} => new {context}{i}(new global::System.Text.Json.JsonSerializerOptions()),")
    for i, entries in sorted(shards.items()):
        calls.append(f"                    {i} => Find{i}(type, create, out converter),")
        lines = [f"            private static int Find{i}(global::System.Type type, bool create, out {SERIALIZATION}JsonConverter? converter)",
                 "            {", "                converter = null;"]
        for t, converter in entries:
            lines.extend([f"                if (type == typeof({t}))", "                {",
                          f"                    if (create) converter = new {converter}();",
                          f"                    return {destinations[t]};", "                }"])
        methods.append("\n".join(lines + ["                return -1;", "            }"]))
    router = f"""        {MARKER}
        private sealed class LazyEnumJsonConverterFactory : {SERIALIZATION}JsonConverterFactory
        {{
            public override bool CanConvert(global::System.Type typeToConvert) =>
                Find(typeToConvert, false, out _) >= 0;

            public override {SERIALIZATION}JsonConverter CreateConverter(
                global::System.Type typeToConvert, global::System.Text.Json.JsonSerializerOptions options)
            {{
                Find(typeToConvert, true, out var converter);
                return converter ?? throw new global::System.NotSupportedException($"No generated enum converter is registered for '{{typeToConvert}}'.");
            }}

            internal static int Find(global::System.Type type, bool create, out {SERIALIZATION}JsonConverter? converter)
            {{
                converter = null;
                var target = global::System.Nullable.GetUnderlyingType(type) ?? type;
                if (!target.IsEnum || target.Assembly != typeof(SourceGenerationContext).Assembly) return -1;
                uint hash = 0;
                foreach (var c in target.Name) hash = unchecked(hash * 31u + c);
                return (hash % {BUCKETS}u) switch
                {{
{chr(10).join(calls)}
                    _ => -1,
                }};
            }}

{chr(10).join(methods)}
        }}

"""
    index = prefix.index("    internal sealed partial class " + context)
    index = prefix.rindex("    /// <summary>", 0, index)
    suffix = source[end:]
    changes = {
        f"IJsonTypeInfoResolver?[{size}]": f"IJsonTypeInfoResolver?[{total}]",
        "                for (var index = 0; index < _resolvers.Length; index++)":
            f"""                var direct = LazyEnumJsonConverterFactory.Find(type, false, out _);
                if (direct >= 0) return GetResolver(direct).GetTypeInfo(type, options);
                for (var index = 0; index < {size}; index++)""",
        "                    _ => throw new global::System.ArgumentOutOfRangeException(nameof(index)),":
            "\n".join(constructors) + "\n                    _ => throw new global::System.ArgumentOutOfRangeException(nameof(index)),",
    }
    for before, after in changes.items():
        if suffix.count(before) != 1:
            raise ValueError(f"AutoSDK resolver changed: {before}")
        suffix = suffix.replace(before, after)
    return prefix[:index] + "\n".join(declarations) + prefix[index:] + router + suffix


if __name__ == "__main__":
    path = Path(sys.argv[1]) / "tryAGI.GitHub.Core/Generated/tryAGI.GitHub.JsonSerializerContext.g.cs"
    original = path.read_text(encoding="utf-8-sig")
    updated = partition(original, Path(sys.argv[1]).parent / "original-enum-routes.txt")
    if original != updated:
        path.write_text(updated, encoding="utf-8")
