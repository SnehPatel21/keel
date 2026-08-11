# Turns the Keel specification HTML into an editable Word document.
#
# Written rather than reached for, because neither pandoc nor LibreOffice is
# available here and python-docx is not installed. A .docx is a zip of a few
# XML parts, which is a couple of hundred lines to emit directly and leaves no
# dependency for anyone who later has to regenerate it.
#
# It reads the SAME html the web version is published from, so the two cannot
# drift: change the spec once, regenerate both.

import io, os, re, sys, zipfile
from html.parser import HTMLParser
from xml.sax.saxutils import escape

SRC = sys.argv[1]
OUT = sys.argv[2]

# --------------------------------------------------------------------------
# Parse the HTML into a flat list of blocks. Only the structures the document
# actually uses are handled; anything else is deliberately dropped rather than
# guessed at, so a surprise in the source shows up as a missing block instead
# of as silent nonsense.
# --------------------------------------------------------------------------
class SpecParser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.blocks = []
        self.stack = []          # open tag names
        self.cls = []            # class attr per open tag
        self.buf = []            # runs: (text, bold, mono)
        self.mode = None         # current block type
        self.skip = 0            # inside <style>/<script>/<nav>
        self.bold = 0
        self.mono = 0
        self.li = []
        self.table = None
        self.row = None
        self.cell = None
        self.in_head = False
        self.in_nav = 0
        self.in_note = False
        self.note_depth = 0
        self.span_stack = []

    # ---- helpers
    def _class(self, attrs):
        return dict(attrs).get('class', '')

    def _flush(self):
        text = ''.join(t for t, _, _ in self.buf).strip()
        if self.mode and text:
            self.blocks.append((self.mode, list(self.buf)))
        self.buf = []
        self.mode = None

    def _run(self, data):
        if self.skip:
            return
        if self.cell is not None:
            self.cell.append((data, bool(self.bold), bool(self.mono)))
        elif self.mode:
            self.buf.append((data, bool(self.bold), bool(self.mono)))

    # ---- tags
    def handle_starttag(self, tag, attrs):
        c = self._class(attrs)
        if tag in ('style', 'script'):
            self.skip += 1
            return
        if self.skip:
            return
        # The table of contents is kept, not skipped. In the web version it is
        # a column of anchors; in Word it is the only navigation a reader gets,
        # so it earns its place. Its <li>s already carry their own numbers, so
        # they render as plain indented lines rather than an auto-numbered list
        # that would print "1. 1 Purpose and scope".
        if tag == 'nav':
            self.in_nav += 1
            return

        if tag in ('h1', 'h2', 'h3'):
            self._flush(); self.mode = tag
        elif tag == 'p':
            self._flush()
            if 'eyebrow' in c or c == 'h':
                self.mode = 'eyebrow'
            else:
                self.mode = 'notep' if self.in_note else 'p'
        elif tag in ('strong', 'b'):
            self.bold += 1
        elif tag in ('code', 'span'):
            # A stack, because the effect a </span> undoes depends on which
            # class opened it. Decrementing unconditionally would let a plain
            # <span> cancel the emphasis of an enclosing one.
            if 'mono' in c or tag == 'code':
                self.mono += 1; self.span_stack.append('mono')
            elif c.split()[:1] == ['st']:
                # Status pills ("Delivered", "Planned") are emphasis, not code
                # -- setting them in Consolas would read as a literal value.
                self.bold += 1; self.span_stack.append('bold')
            else:
                if c == 'name':
                    self._flush(); self.mode = 'brand'
                elif c == 'tag':
                    self._flush(); self.mode = 'eyebrow'
                self.span_stack.append(None)
        elif tag == 'dl':
            self._flush()
            self.table = {'caption': '', 'head': [], 'rows': []}
        elif tag in ('dt', 'dd'):
            self.cell = []
        elif tag == 'ul':
            self._flush(); self.li = []
        elif tag == 'li':
            self._flush(); self.mode = 'toc' if self.in_nav else 'li'
        elif tag == 'table':
            self._flush()
            self.table = {'caption': '', 'head': [], 'rows': []}
        elif tag == 'caption':
            self._flush(); self.mode = 'caption'
        elif tag == 'thead':
            self.in_head = True
        elif tag == 'tr':
            self.row = []
        elif tag in ('td', 'th'):
            self.cell = []
        elif tag == 'div':
            # Track div depth only once inside a note, so the note's closing
            # </div> is the one that ends it and not some inner wrapper.
            if self.in_note:
                self.note_depth += 1
            elif 'note' in c.split():
                self._flush()
                self.in_note = True
                self.note_depth = 1
        elif tag == 'br':
            self._run(' ')

    def handle_endtag(self, tag):
        if tag in ('style', 'script'):
            self.skip = max(0, self.skip - 1)
            return
        if self.skip:
            return
        if tag == 'nav':
            self._flush()
            self.in_nav = max(0, self.in_nav - 1)
            self.blocks.append(('pagebreak', []))
            return

        if tag in ('h1', 'h2', 'h3', 'p', 'li', 'caption'):
            if tag == 'caption' and self.table is not None:
                self.table['caption'] = ''.join(t for t, _, _ in self.buf).strip()
                self.buf = []; self.mode = None
            else:
                self._flush()
        elif tag in ('strong', 'b'):
            self.bold = max(0, self.bold - 1)
        elif tag in ('code', 'span'):
            eff = self.span_stack.pop() if self.span_stack else None
            if eff == 'mono':
                self.mono = max(0, self.mono - 1)
            elif eff == 'bold':
                self.bold = max(0, self.bold - 1)
            elif self.mode in ('brand', 'eyebrow'):
                self._flush()
        elif tag == 'dt':
            if self.table is not None and self.cell is not None:
                self.row = [list(self.cell)]
            self.cell = None
        elif tag == 'dd':
            if self.table is not None and self.cell is not None:
                self.table['rows'].append((self.row or [[]]) + [list(self.cell)])
            self.cell = None
            self.row = None
        elif tag == 'dl':
            if self.table is not None:
                self.blocks.append(('table', self.table))
            self.table = None
        elif tag in ('td', 'th'):
            if self.row is not None and self.cell is not None:
                self.row.append(list(self.cell))
            self.cell = None
        elif tag == 'tr':
            if self.table is not None and self.row:
                if self.in_head:
                    self.table['head'] = self.row
                else:
                    self.table['rows'].append(self.row)
            self.row = None
        elif tag == 'thead':
            self.in_head = False
        elif tag == 'table':
            if self.table is not None:
                self.blocks.append(('table', self.table))
            self.table = None
        elif tag == 'div' and self.in_note:
            self.note_depth -= 1
            if self.note_depth <= 0:
                self._flush()
                self.in_note = False

    def handle_data(self, data):
        if not self.skip:
            self._run(re.sub(r'\s+', ' ', data))


with io.open(SRC, encoding='utf-8') as f:
    html = f.read()

# The document title lives in <title>; take it before parsing the body.
m = re.search(r'<title>([^<]*)</title>', html)
doc_title = m.group(1).strip() if m else 'Specification'

p = SpecParser()
p.feed(html)
p._flush()
blocks = p.blocks

# --------------------------------------------------------------------------
# Emit WordprocessingML.
# --------------------------------------------------------------------------
ACCENT = '0E6C76'
INK = '0B1920'
MUTED = '4E6675'
HEADBG = 'EEF3F5'

def runs_xml(runs, base_size=20, color=None, force_bold=False):
    # w:rPr is an ordered sequence in the schema (rFonts, b, color, sz, szCs),
    # not a bag. Word forgives a wrong order; LibreOffice and any validating
    # reader do not, so build it in schema order rather than as convenient.
    out = []
    for text, bold, mono in runs:
        if not text:
            continue
        props = ''
        if mono:
            props += '<w:rFonts w:ascii="Consolas" w:hAnsi="Consolas"/>'
        if bold or force_bold:
            props += '<w:b/>'
        if color:
            props += '<w:color w:val="%s"/>' % color
        props += '<w:sz w:val="%d"/><w:szCs w:val="%d"/>' % (base_size, base_size)
        out.append('<w:r><w:rPr>%s</w:rPr><w:t xml:space="preserve">%s</w:t></w:r>'
                   % (props, escape(text)))
    return ''.join(out) or '<w:r><w:t/></w:r>'

def para(runs, style=None, size=20, color=None, bold=False, space_after=140):
    ppr = ['<w:spacing w:after="%d" w:line="276" w:lineRule="auto"/>' % space_after]
    if style:
        ppr.insert(0, '<w:pStyle w:val="%s"/>' % style)
    return ('<w:p><w:pPr>%s</w:pPr>%s</w:p>'
            % (''.join(ppr), runs_xml(runs, size, color, bold)))

def cell_xml(runs, width, header=False):
    shade = ('<w:shd w:val="clear" w:color="auto" w:fill="%s"/>' % HEADBG) if header else ''
    body = ('<w:p><w:pPr><w:spacing w:before="40" w:after="40"/></w:pPr>%s</w:p>'
            % runs_xml(runs, 18, MUTED if header else None, header))
    return ('<w:tc><w:tcPr><w:tcW w:w="%d" w:type="dxa"/>%s'
            '<w:tcMar><w:top w:w="60" w:type="dxa"/><w:bottom w:w="60" w:type="dxa"/>'
            '<w:left w:w="90" w:type="dxa"/><w:right w:w="90" w:type="dxa"/></w:tcMar>'
            '</w:tcPr>%s</w:tc>' % (width, shade, body))

def table_xml(t):
    cols = max([len(t['head'])] + [len(r) for r in t['rows']] + [1])
    total = 9360
    w = total // cols
    borders = ('<w:tblBorders>'
               + ''.join('<w:%s w:val="single" w:sz="4" w:space="0" w:color="C9D6DC"/>' % s
                         for s in ('top', 'left', 'bottom', 'right', 'insideH', 'insideV'))
               + '</w:tblBorders>')
    grid = '<w:tblGrid>%s</w:tblGrid>' % ''.join('<w:gridCol w:w="%d"/>' % w for _ in range(cols))

    rows = []
    if t['head']:
        head = t['head'] + [[]] * (cols - len(t['head']))
        cells = ''.join(cell_xml(c, w, True) for c in head)
        # tblHeader repeats the header row on every page, which is the whole
        # reason long specification tables stay readable in print.
        rows.append('<w:tr><w:trPr><w:tblHeader/></w:trPr>%s</w:tr>' % cells)
    for r in t['rows']:
        r = r + [[]] * (cols - len(r))
        rows.append('<w:tr>%s</w:tr>' % ''.join(cell_xml(c, w) for c in r))

    out = ''
    if t['caption']:
        out += para([(t['caption'], False, False)], size=16, color=MUTED,
                    bold=True, space_after=60)
    out += ('<w:tbl><w:tblPr><w:tblW w:w="%d" w:type="dxa"/>%s'
            '<w:tblLayout w:type="fixed"/></w:tblPr>%s%s</w:tbl>'
            % (total, borders, grid, ''.join(rows)))
    out += '<w:p><w:pPr><w:spacing w:after="120"/></w:pPr></w:p>'
    return out

body = []
for kind, payload in blocks:
    if kind == 'table':
        body.append(table_xml(payload))
    elif kind == 'brand':
        body.append(para(payload, None, 40, ACCENT, True, 40))
    elif kind == 'h1':
        body.append(para(payload, 'Title', 56, INK, True, 160))
    elif kind == 'h2':
        body.append(para(payload, 'Heading1', 30, ACCENT, True, 120))
    elif kind == 'h3':
        body.append(para(payload, 'Heading2', 24, INK, True, 100))
    elif kind == 'eyebrow':
        body.append(para(payload, None, 16, ACCENT, True, 60))
    elif kind == 'notep':
        # A note is a callout on the web page; without the border and tint it
        # would flatten into ordinary body text and lose its emphasis here.
        body.append('<w:p><w:pPr>'
                    '<w:pBdr><w:left w:val="single" w:sz="18" w:space="8" '
                    'w:color="%s"/></w:pBdr>'
                    '<w:shd w:val="clear" w:color="auto" w:fill="F2F7F8"/>'
                    '<w:spacing w:before="120" w:after="160"/>'
                    '<w:ind w:left="200" w:right="200"/></w:pPr>%s</w:p>'
                    % (ACCENT, runs_xml(payload, 19)))
    elif kind == 'pagebreak':
        body.append('<w:p><w:r><w:br w:type="page"/></w:r></w:p>')
    elif kind == 'toc':
        body.append('<w:p><w:pPr><w:spacing w:after="40"/>'
                    '<w:ind w:left="340"/></w:pPr>%s</w:p>'
                    % runs_xml(payload, 20))
    elif kind == 'li':
        body.append('<w:p><w:pPr><w:pStyle w:val="ListParagraph"/>'
                    '<w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr>'
                    '<w:spacing w:after="60"/></w:pPr>%s</w:p>' % runs_xml(payload, 20))
    else:
        body.append(para(payload))

document = (
  '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
  '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
  '<w:body>' + ''.join(body) +
  '<w:sectPr><w:pgSz w:w="11906" w:h="16838"/>'
  '<w:pgMar w:top="1080" w:right="1080" w:bottom="1080" w:left="1080" '
  'w:header="708" w:footer="708" w:gutter="0"/></w:sectPr>'
  '</w:body></w:document>')

styles = (
  '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
  '<w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
  '<w:docDefaults><w:rPrDefault><w:rPr>'
  '<w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:cs="Calibri"/>'
  '<w:sz w:val="20"/><w:szCs w:val="20"/><w:color w:val="' + INK + '"/>'
  '</w:rPr></w:rPrDefault></w:docDefaults>'
  '<w:style w:type="paragraph" w:default="1" w:styleId="Normal">'
  '<w:name w:val="Normal"/></w:style>'
  '<w:style w:type="paragraph" w:styleId="Title"><w:name w:val="Title"/>'
  '<w:basedOn w:val="Normal"/><w:qFormat/>'
  '<w:rPr><w:b/><w:sz w:val="56"/><w:color w:val="' + INK + '"/></w:rPr></w:style>'
  '<w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/>'
  '<w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/>'
  '<w:pPr>'
  '<w:pBdr><w:bottom w:val="single" w:sz="8" w:space="4" w:color="9FB3BC"/></w:pBdr>'
  '<w:spacing w:before="320"/><w:outlineLvl w:val="0"/></w:pPr>'
  '<w:rPr><w:b/><w:sz w:val="30"/><w:color w:val="' + ACCENT + '"/></w:rPr></w:style>'
  '<w:style w:type="paragraph" w:styleId="Heading2"><w:name w:val="heading 2"/>'
  '<w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/>'
  '<w:pPr><w:spacing w:before="240"/><w:outlineLvl w:val="1"/></w:pPr>'
  '<w:rPr><w:b/><w:sz w:val="24"/></w:rPr></w:style>'
  '<w:style w:type="paragraph" w:styleId="ListParagraph">'
  '<w:name w:val="List Paragraph"/><w:basedOn w:val="Normal"/><w:qFormat/>'
  '<w:pPr><w:ind w:left="425"/></w:pPr></w:style>'
  '</w:styles>')

numbering = (
  '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
  '<w:numbering xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
  '<w:abstractNum w:abstractNumId="0"><w:lvl w:ilvl="0">'
  '<w:start w:val="1"/><w:numFmt w:val="bullet"/><w:lvlText w:val="•"/>'
  '<w:lvlJc w:val="left"/><w:pPr><w:ind w:left="425" w:hanging="284"/></w:pPr>'
  '<w:rPr><w:rFonts w:ascii="Symbol" w:hAnsi="Symbol"/></w:rPr>'
  '</w:lvl></w:abstractNum>'
  '<w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num></w:numbering>')

core = (
  '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
  '<cp:coreProperties '
  'xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" '
  'xmlns:dc="http://purl.org/dc/elements/1.1/">'
  '<dc:title>' + escape(doc_title) + '</dc:title>'
  '<dc:subject>Product Specification</dc:subject>'
  '</cp:coreProperties>')

content_types = (
  '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
  '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
  '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
  '<Default Extension="xml" ContentType="application/xml"/>'
  '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>'
  '<Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>'
  '<Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/>'
  '<Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>'
  '</Types>')

rels = (
  '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
  '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
  '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>'
  '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>'
  '</Relationships>')

doc_rels = (
  '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
  '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
  '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>'
  '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering" Target="numbering.xml"/>'
  '</Relationships>')

os.makedirs(os.path.dirname(OUT) or '.', exist_ok=True)
with zipfile.ZipFile(OUT, 'w', zipfile.ZIP_DEFLATED) as z:
    z.writestr('[Content_Types].xml', content_types)
    z.writestr('_rels/.rels', rels)
    z.writestr('docProps/core.xml', core)
    z.writestr('word/_rels/document.xml.rels', doc_rels)
    z.writestr('word/document.xml', document)
    z.writestr('word/styles.xml', styles)
    z.writestr('word/numbering.xml', numbering)

tables = sum(1 for k, _ in blocks if k == 'table')
print('blocks: %d  tables: %d  -> %s (%d bytes)'
      % (len(blocks), tables, OUT, os.path.getsize(OUT)))
