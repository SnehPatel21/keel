using YamlDotNet.Serialization;
using YamlDotNet.Serialization.NamingConventions;

namespace Keel.Config;

/// <summary>A loaded configuration tree, indexed by resource reference.</summary>
public sealed class ConfigSet
{
    private readonly Dictionary<string, Resource> _byRef = new(StringComparer.Ordinal);

    public IReadOnlyDictionary<string, Resource> ByRef => _byRef;
    public IEnumerable<ParameterResource>  Parameters   => _byRef.Values.OfType<ParameterResource>();
    public IEnumerable<TemplateResource>   Templates    => _byRef.Values.OfType<TemplateResource>();
    public IEnumerable<DictionaryResource> Dictionaries => _byRef.Values.OfType<DictionaryResource>();
    public IEnumerable<UomResource>        Uoms         => _byRef.Values.OfType<UomResource>();

    internal void Add(Resource r)
    {
        if (_byRef.TryGetValue(r.Ref, out var existing))
            throw new ConfigException(
                $"Duplicate resource {r.Ref}: defined in both '{existing.SourceFile}' and '{r.SourceFile}'.");
        _byRef[r.Ref] = r;
    }

    public int Count => _byRef.Count;
}

public sealed class ConfigException(string message) : Exception(message);

public static class ConfigLoader
{
    /// <summary>
    /// Lenient, and used ONLY to read `kind` and `apiVersion` before the real
    /// shape is known. It must ignore everything else, because at this point
    /// every other key legitimately belongs to a type we have not selected yet.
    /// </summary>
    private static readonly IDeserializer KindProbeReader = new DeserializerBuilder()
        .WithNamingConvention(CamelCaseNamingConvention.Instance)
        .IgnoreUnmatchedProperties()
        .Build();

    private static readonly IDeserializer Deserializer = new DeserializerBuilder()
        .WithNamingConvention(CamelCaseNamingConvention.Instance)
        // Unknown keys are an ERROR, not something to ignore. A typo in a
        // template key would otherwise silently produce a template that does
        // not do what its author wrote, and no one would find out until a
        // plant relied on it.
        .WithEnforceRequiredMembers()
        .Build();

    private static readonly ISerializer Serializer = new SerializerBuilder()
        .WithNamingConvention(CamelCaseNamingConvention.Instance)
        .ConfigureDefaultValuesHandling(DefaultValuesHandling.OmitNull |
                                        DefaultValuesHandling.OmitEmptyCollections)
        .Build();

    public static ConfigSet LoadDirectory(string root)
    {
        if (!Directory.Exists(root))
            throw new ConfigException($"Config directory '{root}' does not exist.");

        var set = new ConfigSet();
        var files = Directory.EnumerateFiles(root, "*.yaml", SearchOption.AllDirectories)
                             .Concat(Directory.EnumerateFiles(root, "*.yml", SearchOption.AllDirectories))
                             // Deterministic order so diagnostics are stable.
                             .OrderBy(f => f, StringComparer.Ordinal);

        foreach (var f in files)
            foreach (var r in LoadFile(f))
                set.Add(r);
        return set;
    }

    /// <summary>
    /// Loads every document in a file. Multi-document files (separated by
    /// '---') are supported because grouping related parameters in one file is
    /// how people actually want to author this.
    /// </summary>
    public static IReadOnlyList<Resource> LoadFile(string path)
    {
        var text = File.ReadAllText(path);
        try
        {
            return SplitDocuments(text)
                   .Select(doc => Parse(doc, path))
                   .ToList();
        }
        catch (ConfigException) { throw; }
        catch (Exception ex)
        {
            throw new ConfigException($"{path}: {ex.Message}");
        }
    }

    /// <summary>
    /// Splits a YAML stream into documents using the real parser rather than
    /// searching for '---' in the text, so a separator appearing inside a
    /// block scalar or a quoted string does not split a document in half.
    /// </summary>
    private static IEnumerable<string> SplitDocuments(string text)
    {
        var stream = new YamlDotNet.RepresentationModel.YamlStream();
        stream.Load(new StringReader(text));

        foreach (var doc in stream.Documents)
        {
            using var sw = new StringWriter();
            var single = new YamlDotNet.RepresentationModel.YamlStream(doc);
            single.Save(sw, assignAnchors: false);
            yield return sw.ToString();
        }
    }

    public static Resource Parse(string yaml, string? sourceFile = null)
    {
        // Peek at `kind` first: the concrete type determines the whole shape,
        // and YamlDotNet needs to know it before deserialising.
        var probe = KindProbeReader.Deserialize<KindProbe>(yaml)
            ?? throw new ConfigException($"{sourceFile}: empty document.");

        if (string.IsNullOrWhiteSpace(probe.Kind))
            throw new ConfigException($"{sourceFile}: missing 'kind'.");
        if (probe.ApiVersion != "keel/v1")
            throw new ConfigException(
                $"{sourceFile}: unsupported apiVersion '{probe.ApiVersion}'. Expected 'keel/v1'.");

        Resource r = probe.Kind switch
        {
            "Parameter"  => Deserializer.Deserialize<ParameterResource>(yaml),
            "Template"   => Deserializer.Deserialize<TemplateResource>(yaml),
            "Dictionary" => Deserializer.Deserialize<DictionaryResource>(yaml),
            "Uom"        => Deserializer.Deserialize<UomResource>(yaml),
            _ => throw new ConfigException($"{sourceFile}: unknown kind '{probe.Kind}'.")
        };

        // Belt and braces: the declared kind and the type it was deserialised
        // into must agree, so a hand-edited or generated document cannot claim
        // to be one thing and be parsed as another.
        if (!string.Equals(r.Kind, r.ExpectedKind, StringComparison.Ordinal))
            throw new ConfigException(
                $"{sourceFile}: document declares kind '{r.Kind}' but was parsed as '{r.ExpectedKind}'.");

        return r with { SourceFile = sourceFile };
    }

    /// <summary>
    /// Canonical YAML. Round-tripping must be byte-stable, otherwise `diff`
    /// reports noise and nobody trusts it.
    /// </summary>
    public static string ToCanonicalYaml(Resource r) => Serializer.Serialize(r);

    private sealed class KindProbe
    {
        public string? ApiVersion { get; set; }
        public string? Kind { get; set; }
    }
}
