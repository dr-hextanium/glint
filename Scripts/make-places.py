#!/usr/bin/env python3
"""Writes Sources/QuickbarCore/Resources/places.txt from GeoNames data. Run by hand to refresh it.

Usage: make-places.py [-v] [DIRECTORY], with cities15000.zip, countryInfo.txt, admin1CodesASCII.txt and admin2Codes.txt
already in it, else they are downloaded. With -v it also prints the names that are left out.

The file has a source line, a line of time zones, a line of countries, states and provinces, then
`Name|number of its time zone`, sorted by `key`. A name that a place in another time zone has too gets
`|number of its country, state or province` as well, so that the answer can say which one it is about. So does
every city in the US and Canada but the largest, since most share their name with a town too small for GeoNames' list.
Places.swift looks names up with a binary search, so its `Place.key` must do the same as `key` here.

A name that places in different time zones share, cities, their sections, regions or counties, goes to the largest only when it is much larger than the others.
Otherwise the name is left out, since no answer is better than a wrong one. Places.swift has the well-known ones.

GeoNames changes its files every day, so their hashes cannot be fixed here. They are printed, with what changed in
places.txt. Look at both before committing it.
"""

import argparse
import hashlib
import io
import re
import sys
import unicodedata
import urllib.request
import zipfile
from collections import defaultdict
from datetime import datetime, timedelta, timezone
from functools import cache
from pathlib import Path
from zoneinfo import ZoneInfo

GEONAMES = "https://download.geonames.org/export/dump"
OUTPUT = Path(__file__).resolve().parent.parent / "Sources/QuickbarCore/Resources/places.txt"
SOURCE = ("GeoNames cities15000, countryInfo and admin codes, https://www.geonames.org, changed: selected and "
          "shortened. "
          "CC BY 4.0, https://creativecommons.org/licenses/by/4.0/")

# Smaller cities are left out, except capitals of countries and of their first-level regions.
POPULATION = 30_000
# How many times larger than any namesake in another time zone a city has to be.
MARGIN = 5
# Cities in the US and Canada above this need no state or province, everybody knows which New York is meant.
CLEAR = 2_000_000
# The GeoNames code for a section of a city, Hollywood or Chelsea.
SECTIONS = ("PPLX",)

LETTERS = str.maketrans({"ø": "o", "Ø": "O", "ł": "l", "Ł": "L", "ß": "ss", "đ": "d", "Đ": "D", "ı": "i",
                         "æ": "ae", "Æ": "AE", "œ": "oe", "Œ": "OE", "ð": "d", "Ð": "D", "þ": "th", "Þ": "TH",
                         "ħ": "h", "Ħ": "H", "‘": "'", "’": "'", "ʻ": "'", "ʼ": "'", "`": "'"})

# English names that GeoNames has only among its alternate names, which carry no language, and cities
# that are clearly the best known although the rule for shared names leaves them out: name, country, GeoNames name if it
# is another.
ALIASES = """
Cologne | DE | Koeln
Seville | ES | Sevilla
Zaragoza | ES
Munchen | DE | Munich
Muenchen | DE | Munich
Nurnberg | DE | Nuremberg
Nuernberg | DE | Nuremberg
Kobenhavn | DK | Copenhagen
Koebenhavn | DK | Copenhagen
Goteborg | SE | Gothenburg
Goeteborg | SE | Gothenburg
Marrakech | MA | Marrakesh
Fez | MA | Fes
Mecca | SA | Makkah
Medina | SA | Madinah
Basra | IQ | Basrah
Bruges | BE | Brugge
Antwerpen | BE | Antwerp
Ghent | BE | Gent
Lucerne | CH | Luzern
Berne | CH | Bern
Venice | IT
Padova | IT | Padua
Parma | IT
Heraklion | GR | Irakleion
Thessaloniki | GR
Porto | PT
Luxembourg City | LU | Luxembourg
Rostov-na-Donu | RU | Rostov-on-Don
Saint Petersburg | RU
Stavropol | RU
Nur-Sultan | KZ | Astana
Cebu | PH | Cebu City
Chittagong | BD | Chattogram
Dacca | BD | Dhaka
Bombay | IN | Mumbai
Calcutta | IN | Kolkata
Madras | IN | Chennai
Bangalore | IN | Bengaluru
Saigon | VN | Ho Chi Minh City
Peking | CN | Beijing
Rangoon | MM | Yangon
Ulaanbaatar | MN | Ulan Bator
Kiev | UA | Kyiv
Kharkov | UA | Kharkiv
Lvov | UA | Lviv
Pusan | KR | Busan
Jeju | KR | Jeju City
Nara | JP | Nara
Penang | MY | George Town
Langkawi | MY | Kuah
Koh Samui | TH | Ko Samui
Thai Nguyen | VN
Port Elizabeth | ZA | Gqeberha
Queretaro | MX | Santiago de Queretaro
Juarez | MX | Ciudad Juarez
Cancun | MX
Tulum | MX
Frankfurt | DE | Frankfurt am Main
Las Palmas | ES | Las Palmas de Gran Canaria
San Fernando del Valle de Catamarca | AR | Catamarca
New York | US | New York City
Montgomery | US
Macon | US
Santa Barbara | US
Greenville | US
Pueblo | US
Frisco | US
Erie | US
Ponce | PR
Palmas | BR
Petropolis | BR
Puno | PE
Islamabad | PK
Colombo | LK
Galle | LK
Dili | TL
Jayapura | ID
Bridgetown | BB
Abadan | IR
Dalaman | TR
Alice Springs | AU
"""

# Countries by names that differ from the ones in countryInfo.txt.
COUNTRY_ALIASES = """
AE | Emirates
AE | The Emirates
AG | Antigua
BA | Bosnia
BQ | Bonaire
BS | The Bahamas
CD | Congo-Kinshasa
CG | Congo-Brazzaville
CI | Cote d'Ivoire
CV | Cape Verde
CZ | Czech Republic
CZ | The Czech Republic
GB | Britain
GB | Great Britain
GB | Northern Ireland
GB | The United Kingdom
GB | The UK
GM | The Gambia
KN | Saint Kitts
KR | Republic of Korea
LA | Lao People's Democratic Republic
MK | Macedonia
MM | Burma
MO | Macau
MV | The Maldives
NL | Holland
NL | Netherlands
PF | Tahiti
PH | The Philippines
PS | Palestine
SY | Syrian Arab Republic
SZ | Swaziland
TL | East Timor
TR | Turkiye
TT | Trinidad
VA | Vatican City
VC | Saint Vincent
XK | Republic of Kosovo
"""

# Towns named like everyday words. `best time` and `5pm reading` are not about them.
WORDS = """
acre alabaster ann antelope archway asker bake banes banning barking barras bell bellflower bend bender bole
bountiful bowie brick brits buckeye burke bury bush centennial centurion chandler clay commonwealth cove date
deal delta dig dinar dire dome drama draper elk enterprise fate fatwa felling fishers fleet forest gap goes gore
grapevine grays hire hit homestead hub jingling keller largo lens liberty lier mango mare marl mascara massa
mentor meads medias moss most normal novena oceanside ogre orange palatine papa papaya paradise paramount pare
parker passos plantation police posse quarto reading save savage seaside shaping shone shush siping sitten
sparks spring stains stow sunrise surprise swords temple than tire toon torrent tump turbo union university
upland uni valence van wadi walnut warder wawer woodland woodlands worms wote
""".split()
PHRASES = ["country club", "east point", "federal way", "high point", "lost mountain", "model town"]


def load(directory, name):
    if directory:
        data = (directory / name).read_bytes()
    else:
        with urllib.request.urlopen(f"{GEONAMES}/{name}", timeout=60) as response:
            data = response.read()
    print(f"SHA-256 {hashlib.sha256(data).hexdigest()}  {name}")
    return data


def readable(text):
    """The places in the text of places.txt by name, with the names of their time zone and state."""
    if not text:
        return {}
    _, zones, details, *lines = text.splitlines()
    zones, details = zones.split(","), details.split("|")
    result = {}
    for line in lines:
        name, zone, *detail = line.split("|")
        result[name] = f"{name} ({', '.join([zones[int(zone)], *(details[int(number)] for number in detail)])})"
    return result


def changes(old, new, limit=20):
    """How many places differ between two texts of places.txt, then the first ones of each kind."""
    old, new = readable(old), readable(new)
    kinds = {
        "added": [new[name] for name in new if name not in old],
        "removed": [old[name] for name in old if name not in new],
        "changed": [f"{old[name]} to {new[name]}" for name in new if name in old and old[name] != new[name]],
    }
    lines = [", ".join(f"{len(places)} {kind}" for kind, places in kinds.items())]
    for kind, places in kinds.items():
        lines += [f"{kind}: {place}" for place in places[:limit]]
        if len(places) > limit:
            lines.append(f"{kind}: {len(places) - limit} more")
    return lines


def ascii_name(text):
    folded = unicodedata.normalize("NFKD", text.translate(LETTERS))
    return "".join(letter for letter in folded if not unicodedata.combining(letter))


def key(text):
    """Same as `Place.key` in Places.swift."""
    result = text.lower().replace("-", " ").replace("'", "").replace(".", "")
    return "saint " + result[3:] if result.startswith("st ") else result


def usable(name):
    return re.fullmatch(r"[A-Za-z][A-Za-z '.-]{2,}", name) and len(name) < 40


@cache
def offsets(zone):
    """Zones with the same offsets all year are the same answer."""
    start = datetime(2024, 1, 1, tzinfo=timezone.utc)
    return tuple((start + timedelta(days=day)).astimezone(ZoneInfo(zone)).utcoffset() for day in range(0, 1461, 7))


def rows(text):
    return [line.split("\t") for line in text.splitlines() if line and not line.startswith("#")]


def table(text):
    return [[field.strip() for field in line.split("|")] for line in text.strip().splitlines()]


# Where people write these letters as two: `Aarhus`, `Tromsoe`, `Malmoe`, `Zuerich`.
TWO_LETTERS = str.maketrans({"å": "aa", "Å": "Aa", "ä": "ae", "Ä": "Ae", "ö": "oe", "Ö": "Oe", "ø": "oe", "Ø": "Oe",
                             "ü": "ue", "Ü": "Ue"})
TWO_LETTER_COUNTRIES = {"AT", "CH", "DE", "DK", "EE", "FI", "FO", "GL", "IS", "LI", "LU", "NO", "SE"}

XINJIANG = "CN.13"


class City:
    def __init__(self, fields):
        self.name, self.ascii, self.country, self.zone = fields[1], fields[2], fields[8], fields[17]
        self.kind, self.population = fields[7], int(fields[14] or 0)
        self.others = fields[3].split(",")
        self.region = f"{self.country}.{fields[10]}"
        self.county = f"{self.region}.{fields[11]}"
        if self.region == XINJIANG:
            # GeoNames has some of its cities in Asia/Shanghai. Places.swift gives this zone both times.
            self.zone = "Asia/Urumqi"

    @property
    def names(self):
        """`Koln` and `Koeln`, but no `UEruemqi`. `Nara` for `Nara-shi`, which only says that it is a city."""
        names = [ascii_name(self.name)]
        if not usable(names[0]):
            names.append(self.ascii)
        if self.country in TWO_LETTER_COUNTRIES:
            names.append(ascii_name(unicodedata.normalize("NFC", self.name).translate(TWO_LETTERS)))
        if self.country in ("JP", "KR"):
            names = [re.sub("-(shi|si|gun|cho)$", "", name) for name in names]
        return [name for name in dict.fromkeys(names) if usable(name)]


def region_populations(cities, regions):
    """How many people live in the cities of the regions and counties with a name, for each time zone."""
    people = defaultdict(int)
    for city in cities:
        if city.kind not in SECTIONS:
            people[city.region, offsets(city.zone)] += city.population
            people[city.county, offsets(city.zone)] += city.population
    names = {code: {key(ascii_name(name)), key(ascii_name(plain))} for code, name, plain, *_ in regions}
    result = defaultdict(dict)
    for (code, zone), population in people.items():
        for name in names.get(code, ()):
            result[name][zone] = max(result[name].get(zone, 0), population)
    return result


def city_names(cities, regions):
    """The cities that own their name, the names that are unclear, and the time zones of everything with a name."""
    named, others = defaultdict(list), defaultdict(int)
    for city in cities:
        for name in city.names:
            named[key(name)].append((city, name))
        for name in map(ascii_name, city.others):
            others[key(name), offsets(city.zone)] = max(others[key(name), offsets(city.zone)], city.population)
    region_people = region_populations(cities, regions)
    zones = {offsets(city.zone) for city in cities}
    result, unclear = {}, []
    for word, options in named.items():
        # A section never owns a name, but it can keep a small town from doing so.
        towns = [option for option in options if option[0].kind not in SECTIONS]
        if not towns:
            continue
        best, name = max(towns, key=lambda option: option[0].population)
        if best.population < POPULATION and best.kind not in ("PPLC", "PPLA"):
            continue
        same = offsets(best.zone)
        rival = max((city.population for city, _ in options if offsets(city.zone) != same), default=0)
        region = max((people for zone, people in region_people[word].items() if zone != same), default=0)
        known_as = max(others.get((word, zone), 0) for zone in zones if zone != same)
        if max(rival, region) * MARGIN > best.population or known_as > best.population:
            unclear.append((best.population, name, best.zone, rival, region, known_as))
        else:
            result[word] = (name, best)
    for word, options in named.items():
        for city, _ in options:
            region_people[word].setdefault(offsets(city.zone), city.population)
    return result, unclear, region_people


def main():
    parser = argparse.ArgumentParser(description="Writes places.txt from GeoNames data.")
    parser.add_argument("directory", nargs="?", type=Path, help="where the GeoNames files are, else downloaded")
    parser.add_argument("-v", action="store_true", dest="verbose", help="print the names that are left out")
    arguments = parser.parse_args()
    directory = arguments.directory
    archive = zipfile.ZipFile(io.BytesIO(load(directory, "cities15000.zip")))
    # Without the ones that are gone.
    cities = [city for city in map(City, rows(archive.read("cities15000.txt").decode("utf-8")))
              if city.kind not in ("PPLH", "PPLQ", "PPLW")]
    states = rows(load(directory, "admin1CodesASCII.txt").decode("utf-8"))
    counties = rows(load(directory, "admin2Codes.txt").decode("utf-8"))
    places, unclear, zones_of = city_names(cities, states + counties)
    for word in WORDS + PHRASES:
        places.pop(word, None)

    for name, country, *original in table(ALIASES):
        city = max((city for city in cities if city.country == country and city.kind not in SECTIONS
                    and (original or [name])[0] in city.names),
                   key=lambda city: city.population)
        if original and name not in map(ascii_name, city.others):
            sys.exit(f"GeoNames does not know {original[0]} as {name}")
        places[key(name)] = (name, city)

    information = rows(load(directory, "countryInfo.txt").decode("utf-8"))
    countries = {fields[0]: ascii_name(fields[4]) for fields in information}
    state_names = {code: ascii_name(name) for code, name, *_ in states}

    def where(city):
        if city.country in ("US", "CA") and city.region in state_names:
            return state_names[city.region]
        return "UK" if city.country == "GB" else countries[city.country]

    def needs_detail(word, city):
        if city.country in ("US", "CA"):
            return city.population <= CLEAR
        return any(zone != offsets(city.zone) for zone in zones_of.get(word, ()))

    places = {word: (name, city.zone, where(city) if needs_detail(word, city) else None)
              for word, (name, city) in places.items()}

    # Without a capital in the city list.
    capitals = {"IL": "Asia/Jerusalem", "IO": "Indian/Chagos", "PS": "Asia/Hebron", "EH": "Africa/El_Aaiun"}
    capitals |= {city.country: city.zone for city in cities if city.kind == "PPLC"}
    others = [(code, name) for code, name in table(COUNTRY_ALIASES) if capitals[code]]
    for code, name in [*countries.items(), *others]:
        # Some islands have no city, and `Bonaire, Saint Eustatius and Saba` is no name to type.
        if code in capitals and usable(name):
            places[key(name)] = (name, capitals[code], None)

    zones = sorted({zone for _, zone, _ in places.values()})
    details = sorted({detail for _, _, detail in places.values() if detail})
    zone_number = {zone: index for index, zone in enumerate(zones)}
    detail_number = {detail: index for index, detail in enumerate(details)}
    lines = [SOURCE, ",".join(zones), "|".join(details)]
    lines += [f"{name}|{zone_number[zone]}" + (f"|{detail_number[detail]}" if detail else "")
              for _, (name, zone, detail) in sorted(places.items())]
    old = OUTPUT.read_text(encoding="ascii") if OUTPUT.exists() else ""
    new = "\n".join(lines) + "\n"
    OUTPUT.write_text(new, encoding="ascii")
    print(f"{len(places)} places in {len(zones)} time zones, {OUTPUT.stat().st_size} bytes written to {OUTPUT}")
    print("\n".join(changes(old, new)))
    if arguments.verbose:
        for entry in sorted(unclear, reverse=True):
            print("left out", *entry)


if __name__ == "__main__":
    main()
