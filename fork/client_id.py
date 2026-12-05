#!/usr/bin/env python3
"""Write the Nextendo client ID of this build (the environment variable NEXTENDO_CLIENT_ID, the repository variable in CI) into NextendoKit."""
import os
import re
import sys
from pathlib import Path

TARGET = Path(__file__).resolve().parents[1] / 'nextendo/Sources/NextendoKit/BakedClientID.swift'


def main():
    value = os.environ.get('NEXTENDO_CLIENT_ID', '').strip()
    if value and not re.fullmatch(r'[A-Za-z0-9_.-]{1,128}', value):
        print('NEXTENDO_CLIENT_ID has characters a client ID never has', file=sys.stderr)
        return 1
    TARGET.write_text(f'enum BakedClientID {{\n    static let value = "{value}"\n}}\n', encoding='utf-8')
    print(f'Nextendo client ID: {"set" if value else "none (online sign-in needs one in Settings)"}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
