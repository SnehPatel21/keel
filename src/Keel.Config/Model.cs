using YamlDotNet.Serialization;

namespace Keel.Config;

/// <summary>
/// The canonical YAML model. There is exactly ONE representation of
/// configuration: the visual designer and the CLI both emit these shapes,
/// byte-identically. The moment there are two representations, diff and
/// promote stop being trustworthy and the whole approach is worthless.
/// </summary>
public abstract record Resource
{
    public string ApiVersion { get; init; } = "keel/v1";

    /// <summary>
    /// Bound from the YAML `kind` key. Settable because the deserialiser needs
    /// somewhere to put it; <see cref="ExpectedKind"/> is the authority, and
    /// the loader rejects a document whose kind does not match the type it was
    /// deserialised into.
    /// </summary>
    public string Kind { get; init; } = "";

    public required Metadata Metadata { get; init; }

    /// <summary>Where this came from, for error messages. Never serialised.</summary>
    [YamlIgnore] public string? SourceFile { get; init; }

    /// <summary>The type's own identity, independent of the file's contents.</summary>
    [YamlIgnore] public abstract string ExpectedKind { get; }

    [YamlIgnore] public string Ref => $"{ExpectedKind}/{Metadata.Code}";
}

public sealed record Metadata
{
    public required string Code { get; init; }
    public required string Name { get; init; }
    public string? Category { get; init; }
    public string? Description { get; init; }
}

// --------------------------------------------------------------- Parameter

public sealed record ParameterResource : Resource
{
    public override string ExpectedKind => "Parameter";
    public required ParameterSpec Spec { get; init; }
}

public sealed record ParameterSpec
{
    public required string DataType { get; init; }
    public string? Uom { get; init; }
    public int? Precision { get; init; }
    public decimal? MultiplyingFactor { get; init; }
    public LimitPair? SpecLimits { get; init; }
    public LimitPair? AlertLimits { get; init; }
    public LimitPair? ActionLimits { get; init; }
    public string? Dictionary { get; init; }
    public int? MaxLength { get; init; }
    public bool Critical { get; init; }
    public bool Regulatory { get; init; }
    public List<string> Synonyms { get; init; } = [];
}

public sealed record LimitPair
{
    public decimal? Lo { get; init; }
    public decimal? Hi { get; init; }
}

// ---------------------------------------------------------------- Template

public sealed record TemplateResource : Resource
{
    public override string ExpectedKind => "Template";
    public required TemplateSpec Spec { get; init; }
}

public sealed record TemplateSpec
{
    public string? Schedule { get; init; }
    public List<SignatureStep> Signatures { get; init; } = [];
    public required List<SectionSpec> Sections { get; init; }
}

public sealed record SignatureStep
{
    public required string Step { get; init; }
    public required string Meaning { get; init; }
    public List<string> Roles { get; init; } = [];
    public bool DistinctFromPreviousSigner { get; init; }
}

public sealed record SectionSpec
{
    public required string Code { get; init; }
    public required string Title { get; init; }
    public RepeatSpec? Repeat { get; init; }
    public string? VisibleWhen { get; init; }
    public required List<TemplateParameterSpec> Parameters { get; init; }
}

public sealed record RepeatSpec
{
    /// <summary>NONE | MATRIX | PER_ASSET</summary>
    public required string Mode { get; init; }
    public AssetFilter? AssetFilter { get; init; }
    public int? MinRows { get; init; }
    public int? MaxRows { get; init; }
}

public sealed record AssetFilter
{
    public string? Type { get; init; }
    public string? Under { get; init; }
}

public sealed record TemplateParameterSpec
{
    /// <summary>Parameter code this slot binds to.</summary>
    public required string Ref { get; init; }
    public bool Required { get; init; } = true;
    public LimitOverrides? Overrides { get; init; }
    public string? DefaultValue { get; init; }
    public string? VisibleWhen { get; init; }
    public string? RequiredWhen { get; init; }
    public string? Computed { get; init; }
    public bool PhotoRequired { get; init; }
    public string? HelpText { get; init; }
}

public sealed record LimitOverrides
{
    public decimal? SpecLo { get; init; }
    public decimal? SpecHi { get; init; }
    public decimal? AlertLo { get; init; }
    public decimal? AlertHi { get; init; }
    public decimal? ActionLo { get; init; }
    public decimal? ActionHi { get; init; }
}

// ------------------------------------------------------------------- Other

public sealed record DictionaryResource : Resource
{
    public override string ExpectedKind => "Dictionary";
    public required DictionarySpec Spec { get; init; }
}

public sealed record DictionarySpec
{
    public required List<DictionaryOption> Options { get; init; }
}

public sealed record DictionaryOption
{
    public required string Key { get; init; }
    public required string Label { get; init; }
    public string? Color { get; init; }
    public bool Deviation { get; init; }
}

public sealed record UomResource : Resource
{
    public override string ExpectedKind => "Uom";
    public required UomSpec Spec { get; init; }
}

public sealed record UomSpec
{
    public required string Dimension { get; init; }
    public decimal SiFactor { get; init; } = 1m;
    public decimal SiOffset { get; init; }
}
