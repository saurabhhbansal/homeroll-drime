#!/usr/bin/env python3
"""Makes Resources/places.bin, the towns the app names places from (App/Drime/PlaceNames.swift), from GeoNames.

    curl -O https://download.geonames.org/export/dump/cities5000.zip && unzip cities5000.zip
    python3 scripts/places.py cities5000.txt

Data: GeoNames (https://www.geonames.org), CC BY 4.0. Only needed again to bring the towns up to date.
Layout, little endian: "PLC1", count n (UInt32), then n × latitude and n × longitude (Int32, 1/100 000 degree),
n × radius (UInt16, 10 m), n × country (2 letters), and the names as UTF-8, each ended by a line feed. Sorted by latitude."""
import math, struct, sys

# parts of a town, and places that are gone
LEFT_OUT = {'PPLX', 'PPLH', 'PPLQ', 'PPLW', 'PPLCH'}
towns = []
for line in open(sys.argv[1], encoding='utf-8'):
    f = line.rstrip('\n').split('\t')
    name, lat, lon, kind, country, people = f[1].strip(), float(f[4]), float(f[5]), f[7], f[8], int(f[14] or 0)
    if kind in LEFT_OUT or not name or len(country) != 2: continue
    # how far a town of that size reaches: 100 000 people 1.6 km, a million 5 km, never more than 16 km
    towns.append((round(lat * 1e5), round(lon * 1e5), min(1600, round(math.sqrt(people) * 0.5)), country, name))
towns.sort()
n = len(towns)
with open('Resources/places.bin', 'wb') as out:
    out.write(b'PLC1' + struct.pack('<I', n))
    for column, kind in ((0, 'i'), (1, 'i'), (2, 'H')):
        out.write(struct.pack(f'<{n}{kind}', *(t[column] for t in towns)))
    out.write(''.join(t[3] for t in towns).encode('ascii'))
    out.write(''.join(t[4] + '\n' for t in towns).encode('utf-8'))
print(n, 'towns')
