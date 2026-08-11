using System.Globalization;
using System.IO.Compression;
using System.Text;
using System.Xml;

namespace Keel.Api.Reporting;

/// <summary>
/// Writes a single-sheet .xlsx straight to a stream.
///
/// Why no library. ClosedXML and EPPlus both build the whole workbook in
/// memory before writing it, which is exactly the failure mode the plan
/// already flagged: a month of a busy plant is hundreds of thousands of rows,
/// and a report that allocates all of them to hand the browser a file is how a
/// report takes a server down. EPPlus is also commercial for our use, and an
/// on-premise product carries every dependency into every customer's change
/// control, their SBOM and their CVE scanning. An .xlsx is a zip of a handful
/// of XML parts; writing those directly is a couple of hundred lines and it
/// streams.
///
/// One honest limitation: .NET's ZipArchive has no asynchronous write path at
/// all, so bytes leave through synchronous Stream.Write and the response has
/// to opt into that (see FileCallbackResult). What streaming buys here is the
/// memory bound — rows enter the compressor as they are read and are never all
/// resident at once — not asynchrony.
///
/// What this deliberately does NOT do: styles beyond a bold header, formulas,
/// multiple sheets, images, or a shared-string table. Inline strings cost a
/// little size and save holding every distinct string in memory — the right
/// trade for an export. If a report ever needs real formatting, it belongs on
/// the PDF track, not here.
///
/// Numbers are written as numbers so Excel sums them; everything else is an
/// inline string. A value that could be read as a formula is neutralised the
/// same way as in CSV, because "it is a spreadsheet, not a CSV" is not a
/// defence against somebody clicking "enable content".
/// </summary>
public sealed class XlsxWriter : IAsyncDisposable
{
    private readonly ZipArchive _zip;
    private readonly Stream _sheet;
    private readonly XmlWriter _xml;
    private bool _inRow;
    private int _row;

    private XlsxWriter(ZipArchive zip, Stream sheet, XmlWriter xml)
    {
        _zip = zip; _sheet = sheet; _xml = xml;
    }

    public static async Task<XlsxWriter> CreateAsync(Stream output, string sheetName)
    {
        var zip = new ZipArchive(output, ZipArchiveMode.Create, leaveOpen: true);

        await WritePartAsync(zip, "[Content_Types].xml", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
              <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
              <Default Extension="xml" ContentType="application/xml"/>
              <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
              <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
              <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
            </Types>
            """);

        await WritePartAsync(zip, "_rels/.rels", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
              <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
            </Relationships>
            """);

        await WritePartAsync(zip, "xl/_rels/workbook.xml.rels", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
              <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
              <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
            </Relationships>
            """);

        // Excel limits a sheet name to 31 characters and forbids : \ / ? * [ ]
        var safe = new string(sheetName.Where(c => !":\\/?*[]".Contains(c)).ToArray());
        if (safe.Length == 0) safe = "Report";
        if (safe.Length > 31) safe = safe[..31];

        await WritePartAsync(zip, "xl/workbook.xml", $"""
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
                      xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
              <sheets><sheet name="{Escape(safe)}" sheetId="1" r:id="rId1"/></sheets>
            </workbook>
            """);

        // Two cell formats: 0 is plain, 1 is bold. That is the whole style
        // sheet, and it is enough for a header row.
        await WritePartAsync(zip, "xl/styles.xml", """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
              <fonts count="2">
                <font><sz val="11"/><name val="Calibri"/></font>
                <font><b/><sz val="11"/><name val="Calibri"/></font>
              </fonts>
              <fills count="1"><fill><patternFill patternType="none"/></fill></fills>
              <borders count="1"><border/></borders>
              <cellStyleXfs count="1"><xf/></cellStyleXfs>
              <cellXfs count="2">
                <xf xfId="0"/>
                <xf xfId="0" fontId="1" applyFont="1"/>
              </cellXfs>
            </styleSheet>
            """);

        var entry = zip.CreateEntry("xl/worksheets/sheet1.xml",
                                    CompressionLevel.Optimal);
        var sheet = entry.Open();
        var xml = XmlWriter.Create(sheet, new XmlWriterSettings
        {
            Async = true, Encoding = new UTF8Encoding(false), Indent = false,
        });
        await xml.WriteStartDocumentAsync(true);
        await xml.WriteStartElementAsync(null, "worksheet",
            "http://schemas.openxmlformats.org/spreadsheetml/2006/main");
        await xml.WriteStartElementAsync(null, "sheetData", null);

        return new XlsxWriter(zip, sheet, xml);
    }

    public async Task WriteHeaderAsync(params string[] cells)
    {
        await StartRowAsync();
        foreach (var c in cells) await CellAsync(c, bold: true);
        await EndRowAsync();
    }

    /// <summary>
    /// One row. A cell is written as a number when the value parses as one and
    /// the caller said it is numeric — never by sniffing, because a batch
    /// reference like "0012" is not the number twelve and Excel will happily
    /// eat the leading zeros if you let it guess.
    /// </summary>
    public async Task WriteRowAsync(params (string? Value, bool Numeric)[] cells)
    {
        await StartRowAsync();
        foreach (var (v, numeric) in cells)
        {
            if (numeric && decimal.TryParse(v, NumberStyles.Any,
                                            CultureInfo.InvariantCulture, out var d))
                await NumberCellAsync(d);
            else
                await CellAsync(v, bold: false);
        }
        await EndRowAsync();
    }

    private async Task StartRowAsync()
    {
        _row++;
        await _xml.WriteStartElementAsync(null, "row", null);
        await _xml.WriteAttributeStringAsync(null, "r", null,
            _row.ToString(CultureInfo.InvariantCulture));
        _inRow = true;
    }

    private async Task EndRowAsync()
    {
        await _xml.WriteEndElementAsync();
        _inRow = false;
    }

    private async Task CellAsync(string? value, bool bold)
    {
        await _xml.WriteStartElementAsync(null, "c", null);
        await _xml.WriteAttributeStringAsync(null, "t", null, "inlineStr");
        if (bold) await _xml.WriteAttributeStringAsync(null, "s", null, "1");
        await _xml.WriteStartElementAsync(null, "is", null);
        await _xml.WriteElementStringAsync(null, "t", null, Neutralise(value) ?? "");
        await _xml.WriteEndElementAsync();
        await _xml.WriteEndElementAsync();
    }

    private async Task NumberCellAsync(decimal value)
    {
        await _xml.WriteStartElementAsync(null, "c", null);
        await _xml.WriteElementStringAsync(null, "v", null,
            value.ToString(CultureInfo.InvariantCulture));
        await _xml.WriteEndElementAsync();
    }

    /// <summary>
    /// A cell that begins with =, +, - or @ is a formula to a spreadsheet.
    /// Same defence as the CSV path, and for the same reason: the file is
    /// opened by a person who trusts it because it came from their logbook.
    /// </summary>
    private static string? Neutralise(string? v)
    {
        if (string.IsNullOrEmpty(v)) return v;
        return v[0] is '=' or '+' or '-' or '@' or '\t' or '\r' ? "'" + v : v;
    }

    private static string Escape(string s) =>
        s.Replace("&", "&amp;").Replace("<", "&lt;").Replace(">", "&gt;")
         .Replace("\"", "&quot;");

    private static async Task WritePartAsync(ZipArchive zip, string path, string content)
    {
        var entry = zip.CreateEntry(path, CompressionLevel.Optimal);
        await using var s = entry.Open();
        await using var w = new StreamWriter(s, new UTF8Encoding(false));
        await w.WriteAsync(content);
    }

    public async ValueTask DisposeAsync()
    {
        if (_inRow) await _xml.WriteEndElementAsync();
        await _xml.WriteEndElementAsync();   // sheetData
        await _xml.WriteEndElementAsync();   // worksheet
        await _xml.FlushAsync();
        _xml.Dispose();
        await _sheet.DisposeAsync();
        _zip.Dispose();
    }
}
