"""Deterministic plain documents. Only the parent process writes the input tree."""

import itertools
import os
import random

TEXT = (
    "At the station we recorded temperature and water levels near the east bank of the river. "
    "A survey team checked the map and built a new bridge for people walking to the old village. "
    "Engineers reviewed railway tunnel construction reports with details of safety inspections. "
    "The journal lists glass samples, red minerals, folded rock layers and the nearby forest. "
    "Local researchers prepared tables of measurements for the next field season. "
)
LENGTHS = (180, 350, 460, 900, 1750, 2600, 4700, 8700)
SUBJECTS = ("An engineering consultant", "The agricultural department", "The local school", "A group of doctors",
            "A committee of researchers", "The project manager", "Our team", "A government agency",
            "The team leader", "Scientists from the university", "The regional office", "The author")
VERBS = ("recorded", "reviewed", "examined", "investigated", "marked", "published", "changed", "confirmed",
         "estimated", "analysed", "prepared", "evaluated", "compared", "implemented", "adapted", "discussed")
OBJECTS = ("a plan for the local bridge", "forest fire risks", "medical equipment orders", "the summer budget",
           "railway safety measures", "nutrition studies", "pollution in the river", "housing contracts",
           "customer support records", "minerals in soil samples", "a finance application", "a quality report",
           "the cost of water treatment", "fuel and electricity usage", "network speed", "sea temperatures",
           "changes in employment", "the quarterly results", "the proposed time schedule", "a field survey")
PLACES = ("near the school", "beside the coast", "along the village road", "at a nearby laboratory",
          "in the capital", "south of the airport", "outside the city", "at a public meeting", "in the office")
TIMES = ("before winter", "at the start of the week", "on Monday", "during the annual review",
         "on the final day", "last spring", "after the first quarter", "in June", "for the upcoming year")


def name(number):
    return f"note{number:05}.txt"


def marker(number, version):
    return f"receipt{number:05}revision{version:05}"


def varied(number, version):
    size = LENGTHS[number % len(LENGTHS)]
    rng = random.Random(137 * number + version)
    text = marker(number, version) + " "
    while len(text) < size:
        text += " ".join(rng.choice(bucket) for bucket in (SUBJECTS, VERBS, OBJECTS, PLACES, TIMES)) + ". "
    return text[:size]


def body(number, size, version):
    if not size:
        return varied(number, version)
    start = marker(number, version) + " "
    sentences = [f"{s} {number:05}{i:03}. " for i, s in enumerate(TEXT.split(". ")[:-1])]
    if size > 2000:
        stream = (f"{part} field{number:05}sample{index:04}. " for index, part in enumerate(itertools.cycle(sentences)))
        return (start + "".join(itertools.islice(stream, size // 60 + 1)))[:size]
    text = " ".join(sentences)
    return (start + text * (size // len(text) + 1))[:size]


def document(root, number):
    folder = root / "documents"
    return (folder / "project" if number == 0 else folder) / name(number)


def write(root, number, size, version=0):
    path = document(root, number)
    path.write_text(body(number, size, version), encoding="utf-8")
    # Newest first is the indexer's processing order, even after a restart.
    stamp = 1_700_000_000 + 100_000 * version - number
    os.utime(path, (stamp, stamp))


def populate(root, count, size):
    (root / "documents" / "project").mkdir(parents=True)
    for number in range(count):
        write(root, number, size)
