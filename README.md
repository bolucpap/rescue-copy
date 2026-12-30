# rescue-copy

A Bash script that copies a file from failing media, such as old CD-Rs and
DVD-Rs, and recovers every record that can still be read.

## Usage

```bash
./rescue-copy.sh SOURCE_FILE TARGET_FOLDER [RECORD_SIZE]
```

`RECORD_SIZE` defaults to 2048 bytes, the sector size of data CDs and DVDs.

## How it works

1. Creates a zero-filled target file the same size as the source.
2. Tries to copy the whole file with `dd`.
3. On an `Input/output error`, marks that record as bad, splits the rest of the
   range in two, and tries the largest outstanding range next.
4. Repeats until every record has been copied or marked bad.

Readable records land at their correct offsets. Unreadable ones stay as zeroes
and are listed, with byte offsets, in `<target file>.bad`.

For a 128-record file where records 3, 18 and 93 are unreadable:

| Attempt | Records | Result |
|---|---|---|
| 1 | 0-127 | copied 0-2, failed at 3 |
| 2 | 64-127 | copied 64-92, failed at 93 |
| 3 | 4-63 | copied 4-17, failed at 18 |
| 4-7 | 96-127, 34-63, 19-33, 94-95 | all copied |

## Exit status

| Code | Meaning |
|---|---|
| 0 | everything copied |
| 1 | fatal error, such as bad arguments or a full target disk |
| 2 | finished, but some records were unreadable |
| 130 | interrupted |

## Notes

- Needs Bash, GNU coreutils and awk.
- An existing target file is never overwritten, and an interrupted copy cannot
  be resumed.
- Linux usually reads files in 4 KiB pages, so one bad sector can also make its
  neighbour unreadable.
- Tested with simulated read errors only, not yet with a damaged disc.
- To retry bad areas or resume a copy, use
  [GNU ddrescue](https://www.gnu.org/software/ddrescue/).
