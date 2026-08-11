# Verifies the generated .docx is a structurally valid package, not just a zip
# that happens to have the right extension. Checks the things a reader will
# reject on, in the order it would hit them.
import io, re, sys, zipfile
import xml.etree.ElementTree as ET

W = '{http://schemas.openxmlformats.org/wordprocessingml/2006/main}'
path = sys.argv[1]
html = sys.argv[2]
fail = []

z = zipfile.ZipFile(path)

bad = z.testzip()
if bad:
    fail.append('corrupt zip entry: %s' % bad)

required = ['[Content_Types].xml', '_rels/.rels', 'word/document.xml',
            'word/styles.xml', 'word/numbering.xml', 'docProps/core.xml',
            'word/_rels/document.xml.rels']
for r in required:
    if r not in z.namelist():
        fail.append('missing part: %s' % r)

# 1. Every XML part must parse.
for n in z.namelist():
    if n.endswith('.xml') or n.endswith('.rels'):
        try:
            ET.fromstring(z.read(n))
        except ET.ParseError as e:
            fail.append('malformed XML in %s: %s' % (n, e))

doc = ET.fromstring(z.read('word/document.xml'))

# 2. Every relationship the document declares must resolve to a real part.
rels = ET.fromstring(z.read('word/_rels/document.xml.rels'))
for rel in rels:
    tgt = 'word/' + rel.get('Target')
    if tgt not in z.namelist():
        fail.append('dangling relationship -> %s' % tgt)

# 3. Every style referenced by a paragraph must be defined. A missing style is
#    the classic silent failure: the text appears, unstyled, and nobody notices.
styles = ET.fromstring(z.read('word/styles.xml'))
defined = {s.get(W + 'styleId') for s in styles.findall(W + 'style')}
used = {p.get(W + 'val') for p in doc.iter(W + 'pStyle')}
missing = used - defined
if missing:
    fail.append('paragraphs reference undefined styles: %s' % sorted(missing))

# 4. Every numPr must point at a defined w:num.
numbering = ET.fromstring(z.read('word/numbering.xml'))
nums = {n.get(W + 'numId') for n in numbering.findall(W + 'num')}
for ref in doc.iter(W + 'numId'):
    if ref.get(W + 'val') not in nums:
        fail.append('list references undefined numId %s' % ref.get(W + 'val'))

# 5. Tables must be rectangular and match their own grid, or Word renders
#    ragged rows that look like data loss.
for ti, tbl in enumerate(doc.iter(W + 'tbl')):
    grid = len(tbl.find(W + 'tblGrid').findall(W + 'gridCol'))
    for ri, tr in enumerate(tbl.findall(W + 'tr')):
        n = len(tr.findall(W + 'tc'))
        if n != grid:
            fail.append('table %d row %d has %d cells, grid says %d'
                        % (ti, ri, n, grid))

# 6. The content actually made it across. Compare visible text against the
#    source HTML rather than trusting the block count.
# Runs join with no separator WITHIN a paragraph (splitting a word across runs
# is normal and must not introduce a space), but paragraphs and table cells are
# separate blocks and need a break between them -- otherwise the last word of
# one cell welds onto the first word of the next and both read as missing.
text = '\n'.join(''.join(t.text or '' for t in para.iter(W + 't'))
                 for para in doc.iter(W + 'p'))
src = re.sub(r'<(script|style|head)[^>]*>.*?</\1>', ' ',
             io.open(html, encoding='utf-8').read(), flags=re.S)
src = re.sub(r'<[^>]+>', ' ', src)
src = re.sub(r'&[a-z]+;|&#\d+;', ' ', src)


def words(s):
    # Tokens keep interior punctuation so a dropped clause reference like
    # "11.10(a)" is still caught, but edge punctuation is stripped: stripping
    # a tag leaves a space before the following full stop in the HTML and not
    # in the Word text, which would otherwise report every sentence-final
    # bolded word as missing.
    out = set()
    for w in re.findall(r'[A-Za-z][A-Za-z0-9./()-]*', s):
        w = w.strip('.,;:()-')
        if len(w) >= 4:
            out.add(w)
    return out


lost = words(src) - words(text)
if lost:
    fail.append('%d words present in HTML but absent from DOCX: %s'
                % (len(lost), sorted(lost)[:25]))

paras = len(list(doc.iter(W + 'p')))
tables = len(list(doc.iter(W + 'tbl')))
print('parts %d | paragraphs %d | tables %d | characters %d'
      % (len(z.namelist()), paras, tables, len(text)))

if fail:
    print('\nFAIL')
    for f in fail:
        print('  - ' + f)
    sys.exit(1)
print('OK - package is structurally valid and content-complete')
