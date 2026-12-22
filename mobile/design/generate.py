"""Writes the design tokens as source code: generate.py swift|kotlin <tokens.json> <output>"""

import sys

import kotlin_source
import swift_source
import tokens


def main():
    language, source, output = sys.argv[1:]
    write = {"swift": swift_source.write, "kotlin": kotlin_source.write}[language]
    with open(source, encoding="utf-8") as file:
        values = tokens.load(file.read())
    with open(output, "w", encoding="utf-8") as file:
        file.write(write(values))


if __name__ == "__main__":
    try:
        main()
    except tokens.TokenError as error:
        sys.exit(f"tokens.json: {error}")
