#!/usr/bin/env python3
"""Compile the `location` library's data (the one Plausible CE v3.2.2 pins,
github.com/plausible/location @ a89bf79) into crates/pl-db/data/locations.tsv.gz.

Usage: gen_locations.py <location repo checkout> <out.tsv.gz>

Each line is `code<TAB>name<TAB>country`: ISO 3166-1 alpha-2 countries (common_name or name,
then overrides), ISO 3166-2 subdivisions (English translations, then restore, then
override, the order Location.Subdivision.load uses) and GeoNames city ids from
priv/geonames.lite.csv. The first line is `~version<TAB><priv/version>`.
"""
import gzip, io, json, os, sys

src, out = sys.argv[1], sys.argv[2]
p = lambda *a: os.path.join(src, 'priv', *a)
names = {}
countries = {}

for e in json.load(open(p('iso_3166-1.json')))['3166-1']:
    names[e['alpha_2']] = e.get('common_name') or e['name']
for e in json.load(open(p('override', 'iso_3166-1.json'))):
    names[e['alpha_2']] = e.get('common_name') or e['name']

tr = json.load(open(p('iso_3166-2.en-translations.json')))
for e in json.load(open(p('iso_3166-2.json')))['3166-2']:
    names[e['code']] = tr.get(e['code'], e['name'])
for e in json.load(open(p('restore', 'iso_3166-2.json'))):
    names[e['code']] = tr.get(e['code'], e['name'])
for e in json.load(open(p('override', 'iso_3166-2.json'))):
    names[e['code']] = e['name']

for line in open(p('geonames.lite.csv'), encoding='utf-8'):
    parts = line.rstrip('\n').split('\t')
    if len(parts) >= 2 and parts[0].isdigit():
        names[str(int(parts[0]))] = parts[1]
        countries[str(int(parts[0]))] = parts[2].strip() if len(parts) > 2 else ''

version = open(p('version')).read().strip()
buf = io.StringIO()
buf.write(f'~version\t{version}\n')
for k, v in names.items():
    v = v.replace('\t', ' ').replace('\n', ' ').strip()
    cc = countries.get(k, k.split('-')[0] if '-' in k else '')
    if v:
        buf.write(f'{k}\t{v}\t{cc}\n')
with open(out, 'wb') as f:
    with gzip.GzipFile(fileobj=f, mode='wb', compresslevel=9, mtime=0) as g:
        g.write(buf.getvalue().encode('utf-8'))
print(len(names), 'names')
