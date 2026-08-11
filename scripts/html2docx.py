# Turns a Keel HTML document into an editable Word file.
#
# Written rather than reached for, because neither pandoc nor LibreOffice is
# available here and python-docx is not installed. A .docx is a zip of a few
# XML parts, which is a couple of hundred lines to emit directly and leaves no
# dependency for anyone who later has to regenerate it.
#
# It reads the SAME html the web version is published from, so the two cannot
# drift: change the document once, regenerate both formats.
#
# Structure is recognised by tag and class rather than by hard-coded document
# knowledge, so the specification and the product overview -- which look
# nothing alike -- both convert through this one path. check-docx.py fails the
# build if any word in the HTML fails to make it across, which is what stops a
# new structure from being silently dropped.

import io, os, re, sys, zipfile
from html.parser import HTMLParser
from xml.sax.saxutils import escape

SRC = sys.argv[1]
OUT = sys.argv[2]

# Semantic colours for the limit bands, matched to the web palette so the two
# renditions agree about what "Action" looks like.
BAND_COLOR = {'t-good': '126036', 't-alert': '7A5600',
              't-action': '9C480A', 't-spec': '951A1A'}

ACCENT = '0E6C76'
INK = '0B1920'
MUTED = '4E6675'
HEADBG = 'EEF3F5'


def classes(attrs):
    return dict(attrs).get('class', '').split()


class DocParser(HTMLParser):
    """Flattens the page into an ordered list of (kind, payload) blocks.

    A run is (text, bold, italic, mono). Anything the parser does not
    recognise contributes its text to the enclosing block rather than being
    discarded, so an unhandled wrapper costs formatting, never content.
    """

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.blocks = []
        self.buf = []
        self.mode = None
        self.skip = 0
        self.bold = self.italic = self.mono = 0
        self.divs = []           # stack of class-lists, to know what a </div> closes
        self.span_stack = []
        self.table = None
        self.row = None
        self.rowcls = None
        self.cell = None
        self.in_head = False
        self.in_nav = 0
        self.prefix = None       # section/step number awaiting its heading

    # ---- block plumbing --------------------------------------------------
    def _flush(self):
        if self.mode and ''.join(t for t, _, _, _ in self.buf).strip():
            self.blocks.append((self.mode, list(self.buf)))
        self.buf = []
        self.mode = None

    def _open(self, mode):
        self._flush()
        self.mode = mode

    def _run(self, data):
        if self.skip:
            return
        run = (data, bool(self.bold), bool(self.italic), bool(self.mono))
        if self.cell is not None:
            self.cell.append(run)
        elif self.mode:
            self.buf.append(run)

    def _heading(self, kind):
        self._open(kind)
        # A section or step number sits in its own element before the heading.
        # Folding it into the heading keeps it visible without inventing a
        # numbered list that would fight the document's own numbering.
        if self.prefix:
            self.buf.append((self.prefix + '  ', True, False, False))
            self.prefix = None

    def _in(self, name):
        return any(name in c for c in self.divs)

    def _synth_open(self, kind):
        """A CSS figure/band group becomes a real table -- the only honest way
        to carry a bar chart or a colour-coded band into a text document."""
        self._flush()
        self.table = {'caption': '', 'head': [], 'rows': [], 'synth': kind}

    # ---- tags ------------------------------------------------------------
    def handle_starttag(self, tag, attrs):
        c = classes(attrs)
        cs = ' '.join(c)

        if tag in ('style', 'script'):
            self.skip += 1
            return
        if self.skip:
            return

        if tag == 'nav':
            # The table of contents is kept, not skipped. In Word it is the
            # only navigation a reader gets. Its items carry their own numbers,
            # so they render as plain indented lines rather than an auto-
            # numbered list that would print "1. 1 Purpose and scope".
            self.in_nav += 1
        elif tag == 'div':
            self.divs.append(c)
            if 'limits' in c or 'figs' in c:
                self._synth_open('limits' if 'limits' in c else 'figs')
            elif ('band' in c or 'fig' in c) and self.table is not None:
                self.row = []
                self.rowcls = next((x for x in c if x in BAND_COLOR), None)
            elif 'pull' in c:
                self._open('pull')          # text sits directly in the div
            elif 'note' in c or 'panel' in c:
                self._flush()
        elif tag in ('h1', 'h2', 'h3', 'h4'):
            self._heading(tag)
        elif tag == 'p':
            if 'mark' in c:
                self._open('brand')
            elif 'eyebrow' in c:
                self._open('eyebrow')
            elif 'standfirst' in c or 'lede' in c or 'sub' in c:
                self._open('lede')
            elif 'small' in c or 'muted' in c:
                self._open('small')
            elif self._in('note') or self._in('panel'):
                self._open('notep')
            else:
                self._open('p')
        elif tag in ('strong', 'b'):
            self.bold += 1
        elif tag in ('em', 'i'):
            self.italic += 1
        elif tag in ('code', 'span'):
            self._start_span(tag, c, cs)
            return
        elif tag == 'ul' or tag == 'ol':
            self._flush()
        elif tag == 'li':
            self._open('toc' if self.in_nav else 'li')
        elif tag == 'table':
            self._flush()
            self.table = {'caption': '', 'head': [], 'rows': [], 'synth': None}
        elif tag == 'caption':
            self._open('caption')
        elif tag == 'thead':
            self.in_head = True
        elif tag == 'tr':
            self.row = []
            self.rowcls = None
        elif tag in ('td', 'th'):
            self.cell = []
        elif tag == 'dl':
            self._flush()
            self.table = {'caption': '', 'head': [], 'rows': [], 'synth': 'dl'}
        elif tag in ('dt', 'dd'):
            self.cell = []
        elif tag == 'footer':
            self._flush()
        elif tag == 'br':
            self._run(' ')

    def _start_span(self, tag, c, cs):
        # A stack, because what a </span> undoes depends on the class that
        # opened it. Decrementing unconditionally would let a plain <span>
        # cancel the emphasis of an enclosing one.
        if self.row is not None and self.table is not None \
                and self.table['synth'] in ('limits', 'figs'):
            self.cell = []                       # spans ARE the cells here
            self.span_stack.append('cell')
        elif 'mono' in c or tag == 'code':
            self.mono += 1
            self.span_stack.append('mono')
        elif c[:1] == ['st']:
            # Status pills ("Delivered", "Planned") are emphasis, not code --
            # setting them in Consolas would read as a literal value.
            self.bold += 1
            self.span_stack.append('bold')
        elif 'secnum' in c or ('n' in c and self._in('step')):
            self._flush()
            self.mode = 'prefix'
            self.span_stack.append('prefix')
        elif cs == 'name':
            self._open('brand')
            self.span_stack.append(None)
        elif cs == 'tag':
            self._open('eyebrow')
            self.span_stack.append(None)
        else:
            self.span_stack.append(None)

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
        elif tag == 'div':
            self._end_div()
        elif tag in ('h1', 'h2', 'h3', 'h4', 'p', 'li', 'footer'):
            self._flush()
        elif tag == 'caption':
            if self.table is not None:
                self.table['caption'] = ''.join(
                    t for t, _, _, _ in self.buf).strip()
            self.buf = []
            self.mode = None
        elif tag in ('strong', 'b'):
            self.bold = max(0, self.bold - 1)
        elif tag in ('em', 'i'):
            self.italic = max(0, self.italic - 1)
        elif tag in ('code', 'span'):
            self._end_span()
        elif tag in ('td', 'th'):
            if self.row is not None and self.cell is not None:
                self.row.append(list(self.cell))
            self.cell = None
        elif tag == 'tr':
            self._end_row()
        elif tag == 'thead':
            self.in_head = False
        elif tag in ('table', 'dl'):
            self._end_table()
        elif tag == 'dt':
            if self.cell is not None:
                self.row = [list(self.cell)]
            self.cell = None
        elif tag == 'dd':
            if self.table is not None and self.cell is not None:
                self.table['rows'].append(
                    {'cells': (self.row or [[]]) + [list(self.cell)],
                     'cls': None})
            self.cell = None
            self.row = None

    def _end_span(self):
        eff = self.span_stack.pop() if self.span_stack else None
        if eff == 'mono':
            self.mono = max(0, self.mono - 1)
        elif eff == 'bold':
            self.bold = max(0, self.bold - 1)
        elif eff == 'cell':
            if self.row is not None and self.cell is not None:
                self.row.append(list(self.cell))
            self.cell = None
        elif eff == 'prefix':
            self.prefix = ''.join(t for t, _, _, _ in self.buf).strip()
            self.buf = []
            self.mode = None
        elif self.mode in ('brand', 'eyebrow'):
            self._flush()

    def _end_row(self):
        if self.table is not None and self.row:
            if self.in_head:
                self.table['head'] = self.row
            else:
                self.table['rows'].append({'cells': self.row,
                                           'cls': self.rowcls})
        self.row = None
        self.rowcls = None

    def _end_table(self):
        if self.table is not None:
            self.blocks.append(('table', self.table))
        self.table = None

    def _end_div(self):
        c = self.divs.pop() if self.divs else []
        if 'limits' in c or 'figs' in c:
            self._end_table()
        elif ('band' in c or 'fig' in c) and self.table is not None:
            self._end_row()
        elif 'pull' in c or 'note' in c or 'panel' in c:
            self._flush()

    def handle_data(self, data):
        if not self.skip:
            self._run(re.sub(r'\s+', ' ', data))


with io.open(SRC, encoding='utf-8') as f:
    html = f.read()

m = re.search(r'<title>([^<]*)</title>', html)
doc_title = m.group(1).strip() if m else 'Keel'

parser = DocParser()
parser.feed(html)
parser._flush()
blocks = parser.blocks

# --------------------------------------------------------------------------
# Emit WordprocessingML.
#
# w:pPr and w:rPr are ordered sequences in the schema, not bags. Word forgives
# a wrong order; LibreOffice and any validating reader do not, so everything
# below is built in schema order rather than as convenient.
# --------------------------------------------------------------------------
def runs_xml(runs, size=20, color=None, bold=False, italic=False):
    out = []
    for text, b, i, mono in runs:
        if not text:
            continue
        p = ''
        if mono:
            p += '<w:rFonts w:ascii="Consolas" w:hAnsi="Consolas"/>'
        if b or bold:
            p += '<w:b/>'
        if i or italic:
            p += '<w:i/>'
        if color:
            p += '<w:color w:val="%s"/>' % color
        p += '<w:sz w:val="%d"/><w:szCs w:val="%d"/>' % (size, size)
        out.append('<w:r><w:rPr>%s</w:rPr><w:t xml:space="preserve">%s</w:t></w:r>'
                   % (p, escape(text)))
    return ''.join(out) or '<w:r><w:t/></w:r>'


def para(runs, style=None, size=20, color=None, bold=False, italic=False,
         after=140, before=None, ind=None, bdr=None, shd=None):
    p = ''
    if style:
        p += '<w:pStyle w:val="%s"/>' % style
    if bdr:
        p += ('<w:pBdr><w:left w:val="single" w:sz="18" w:space="8" '
              'w:color="%s"/></w:pBdr>' % bdr)
    if shd:
        p += '<w:shd w:val="clear" w:color="auto" w:fill="%s"/>' % shd
    p += '<w:spacing %sw:after="%d" w:line="276" w:lineRule="auto"/>' % (
        ('w:before="%d" ' % before) if before else '', after)
    if ind:
        p += '<w:ind w:left="%d" w:right="%d"/>' % (ind, ind)
    return '<w:p><w:pPr>%s</w:pPr>%s</w:p>' % (
        p, runs_xml(runs, size, color, bold, italic))


def cell_xml(runs, width, header=False, bold=False, color=None, size=18):
    shade = ('<w:shd w:val="clear" w:color="auto" w:fill="%s"/>' % HEADBG) \
        if header else ''
    body = ('<w:p><w:pPr><w:spacing w:before="40" w:after="40"/></w:pPr>%s</w:p>'
            % runs_xml(runs, size, color or (MUTED if header else None),
                       header or bold))
    return ('<w:tc><w:tcPr><w:tcW w:w="%d" w:type="dxa"/>%s'
            '<w:tcMar><w:top w:w="60" w:type="dxa"/><w:bottom w:w="60" w:type="dxa"/>'
            '<w:left w:w="90" w:type="dxa"/><w:right w:w="90" w:type="dxa"/>'
            '</w:tcMar></w:tcPr>%s</w:tc>' % (width, shade, body))


def table_xml(t):
    rows_in = t['rows']
    cols = max([len(t['head'])] + [len(r['cells']) for r in rows_in] + [1])
    total = 9360
    synth = t['synth']
    # A figure or band group reads as a label and its meaning: give the label
    # column a fixed narrow width instead of an even split.
    widths = ([2000] + [(total - 2000) // (cols - 1)] * (cols - 1)) \
        if synth and cols > 1 else [total // cols] * cols

    borders = ('<w:tblBorders>' + ''.join(
        '<w:%s w:val="single" w:sz="4" w:space="0" w:color="C9D6DC"/>' % s
        for s in ('top', 'left', 'bottom', 'right', 'insideH', 'insideV'))
        + '</w:tblBorders>')
    grid = '<w:tblGrid>%s</w:tblGrid>' % ''.join(
        '<w:gridCol w:w="%d"/>' % w for w in widths)

    trs = []
    if t['head']:
        head = t['head'] + [[]] * (cols - len(t['head']))
        # tblHeader repeats the header row on every page, which is the whole
        # reason long tables stay readable in print.
        trs.append('<w:tr><w:trPr><w:tblHeader/></w:trPr>%s</w:tr>'
                   % ''.join(cell_xml(c, widths[i], True)
                             for i, c in enumerate(head)))
    for r in rows_in:
        cells = r['cells'] + [[]] * (cols - len(r['cells']))
        col = BAND_COLOR.get(r['cls'] or '', None)
        tcs = []
        for i, c in enumerate(cells):
            first = (i == 0)
            tcs.append(cell_xml(
                c, widths[i],
                bold=bool(synth) and first,
                color=col if first else None,
                size=22 if (synth == 'figs' and first) else 18))
        trs.append('<w:tr>%s</w:tr>' % ''.join(tcs))

    out = ''
    if t['caption']:
        out += para([(t['caption'], False, False, False)], size=16,
                    color=MUTED, bold=True, after=60)
    out += ('<w:tbl><w:tblPr><w:tblW w:w="%d" w:type="dxa"/>%s'
            '<w:tblLayout w:type="fixed"/></w:tblPr>%s%s</w:tbl>'
            % (total, borders, grid, ''.join(trs)))
    out += '<w:p><w:pPr><w:spacing w:after="120"/></w:pPr></w:p>'
    return out


body = []
for kind, payload in blocks:
    if kind == 'table':
        body.append(table_xml(payload))
    elif kind == 'brand':
        body.append(para(payload, None, 40, ACCENT, True, after=40))
    elif kind == 'h1':
        body.append(para(payload, 'Title', 56, INK, True, after=160))
    elif kind == 'h2':
        body.append(para(payload, 'Heading1', 30, ACCENT, True, after=120))
    elif kind == 'h3':
        body.append(para(payload, 'Heading2', 24, INK, True, after=100))
    elif kind == 'h4':
        body.append(para(payload, 'Heading3', 21, INK, True, after=80))
    elif kind == 'eyebrow':
        body.append(para(payload, None, 16, ACCENT, True, after=60))
    elif kind == 'lede':
        body.append(para(payload, None, 24, MUTED, after=180))
    elif kind == 'small':
        body.append(para(payload, None, 17, MUTED, after=140))
    elif kind == 'pull':
        body.append(para(payload, None, 24, ACCENT, italic=True,
                         after=200, before=160, ind=340))
    elif kind == 'notep':
        # A note is a callout on the web page; without the rule and tint it
        # would flatten into ordinary body text and lose its emphasis here.
        body.append(para(payload, None, 19, after=160, before=120,
                         ind=200, bdr=ACCENT, shd='F2F7F8'))
    elif kind == 'pagebreak':
        body.append('<w:p><w:r><w:br w:type="page"/></w:r></w:p>')
    elif kind == 'toc':
        body.append('<w:p><w:pPr><w:spacing w:after="40"/>'
                    '<w:ind w:left="340"/></w:pPr>%s</w:p>'
                    % runs_xml(payload, 20))
    elif kind == 'li':
        body.append('<w:p><w:pPr><w:pStyle w:val="ListParagraph"/>'
                    '<w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr>'
                    '<w:spacing w:after="60"/></w:pPr>%s</w:p>'
                    % runs_xml(payload, 20))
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
    '<w:color w:val="' + INK + '"/><w:sz w:val="20"/><w:szCs w:val="20"/>'
    '</w:rPr></w:rPrDefault></w:docDefaults>'
    '<w:style w:type="paragraph" w:default="1" w:styleId="Normal">'
    '<w:name w:val="Normal"/></w:style>'
    '<w:style w:type="paragraph" w:styleId="Title"><w:name w:val="Title"/>'
    '<w:basedOn w:val="Normal"/><w:qFormat/>'
    '<w:rPr><w:b/><w:color w:val="' + INK + '"/><w:sz w:val="56"/></w:rPr></w:style>'
    '<w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/>'
    '<w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/><w:pPr>'
    '<w:pBdr><w:bottom w:val="single" w:sz="8" w:space="4" w:color="9FB3BC"/></w:pBdr>'
    '<w:spacing w:before="320"/><w:outlineLvl w:val="0"/></w:pPr>'
    '<w:rPr><w:b/><w:color w:val="' + ACCENT + '"/><w:sz w:val="30"/></w:rPr></w:style>'
    '<w:style w:type="paragraph" w:styleId="Heading2"><w:name w:val="heading 2"/>'
    '<w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/>'
    '<w:pPr><w:spacing w:before="240"/><w:outlineLvl w:val="1"/></w:pPr>'
    '<w:rPr><w:b/><w:sz w:val="24"/></w:rPr></w:style>'
    '<w:style w:type="paragraph" w:styleId="Heading3"><w:name w:val="heading 3"/>'
    '<w:basedOn w:val="Normal"/><w:next w:val="Normal"/><w:qFormat/>'
    '<w:pPr><w:spacing w:before="200"/><w:outlineLvl w:val="2"/></w:pPr>'
    '<w:rPr><w:b/><w:sz w:val="21"/></w:rPr></w:style>'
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
    '<dc:subject>Keel</dc:subject>'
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

print('blocks: %d  tables: %d  -> %s (%d bytes)'
      % (len(blocks), sum(1 for k, _ in blocks if k == 'table'),
         OUT, os.path.getsize(OUT)))
