"""The connector interface. Each connector fetches its source, extracts records and maps them.

A connector:
- names its data source (which must be in the registry and classified allowed);
- retrieves files from an official URL or API, or from local files;
- extracts records from each file and maps them to the data model, keeping
  declared values and units exactly as published;
- matches each record to an existing material through its mapping file, and
  leaves it unmatched (review queue) when no confident match exists.
Validation, change detection, staging and publication are shared (pipeline.py).
"""
import json
from pathlib import Path

from .. import VERSION
from .. import retrieve

MAPPINGS = Path(__file__).resolve().parents[1] / "mappings"


def load_mapping(name):
    return json.loads((MAPPINGS / name).read_text(encoding="utf-8"))


class Connector:
    name = ""               # command-line name
    data_source_id = ""     # registry data_source.id
    version = VERSION
    description = ""

    def add_arguments(self, parser):
        parser.add_argument("--file", action="append", default=[], help="a local copy of the source file (repeatable)")
        parser.add_argument("--url", action="append", default=[], help="an official download URL (repeatable)")

    def options(self, args):
        """Options recorded with the run (no credentials)."""
        return {k: v for k, v in vars(args).items() if k in ("file", "url", "dir", "source_url") and v}

    def retrieve(self, args):
        items = [retrieve.from_file(f) for f in args.file]
        items += [retrieve.from_url(u) for u in args.url]
        if not items:
            raise ValueError(f"{self.name}: give --file or --url")
        return items

    def extract(self, item, args, reference):
        """Yield Record or Ignored for one retrieved file."""
        raise NotImplementedError
