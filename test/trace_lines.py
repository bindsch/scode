#!/usr/bin/env python3
"""Print the lines of a Bash trace that kcov would take for scode's output.

kcov reads the trace line by line. It knows a line by its marker, and it skips
the rest of a single-quoted string. It prints every other line. This reads the
file named by the only argument with the same rules, and exits 1 when there is
such a line.
"""
import sys


def ends_in_quote(line, quoted):
    escaped = False
    for char in line:
        if escaped:
            escaped = False
        elif char == '\\' and not quoted:
            escaped = True
        elif char == "'":
            quoted = not quoted
    return quoted


def main():
    quoted = False
    marker = ''
    markers = 0
    stray = []
    # Only a line feed ends a line here, as in kcov; a carriage return does not.
    with open(sys.argv[1], encoding='utf-8', errors='replace', newline='\n') as trace:
        for line in trace:
            if not quoted:
                if 'kcov@' not in line:
                    stray.append((marker, line.rstrip('\n')))
                    continue
                marker = '@'.join(line[line.index('kcov@'):].split('@')[1:3])
                markers += 1
            quoted = ends_in_quote(line, quoted)
    if not markers:
        sys.exit('the trace has no marker')
    for where, line in stray:
        print(f'{where}: {line}')
    return 1 if stray else 0


if __name__ == '__main__':
    sys.exit(main())
