#!/bin/sh
# Every visit to an address that doesn't exist leaves an empty file of one page (4 KB) behind. They go here, before the start.
# A file of one page can still belong to a real account: then its data is in the -wal file, and it stays.
find data -name '*.sqlite' ! -name metadata.sqlite -size -9 -exec sh -c 'for file; do [ -s "$file-wal" ] || rm -f "$file" "$file-wal" "$file-shm"; done' _ {} +
exec workerd serve relay.capnp "$@"
