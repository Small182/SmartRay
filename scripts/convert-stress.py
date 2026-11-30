import sqlite3, sys, pathlib, marisa_trie
trie = marisa_trie.BytesTrie()
trie.load(sys.argv[1])
path = pathlib.Path(sys.argv[2])
path.unlink(missing_ok=True)
db = sqlite3.connect(path)
db.execute("PRAGMA journal_mode=OFF")
db.execute("PRAGMA synchronous=OFF")
db.execute("CREATE TABLE stress(word TEXT PRIMARY KEY, pos INTEGER NOT NULL) WITHOUT ROWID")
# Merge casing variants conservatively. Ambiguous or multiple stresses are skipped.
db.execute("CREATE TABLE raw(word TEXT PRIMARY KEY, pos INTEGER NOT NULL) WITHOUT ROWID")
batch = []
vowels = set("аеєиіїоуюя")
for key, value in trie.iteritems():
    word = key.lower().replace("’", "'").replace("ʼ", "'")
    pos = value[0] if len(value) == 1 else 0
    if not (0 < pos <= len(word) and word[pos-1] in vowels and sum(c in vowels for c in word) >= 2):
        pos = 0
    batch.append((word,pos))
    if len(batch) >= 10000:
        db.executemany("INSERT INTO raw VALUES (?,?) ON CONFLICT(word) DO UPDATE SET pos=CASE WHEN raw.pos=excluded.pos THEN raw.pos ELSE 0 END",batch)
        batch.clear()
db.executemany("INSERT INTO raw VALUES (?,?) ON CONFLICT(word) DO UPDATE SET pos=CASE WHEN raw.pos=excluded.pos THEN raw.pos ELSE 0 END",batch)
db.execute("INSERT INTO stress SELECT word,pos FROM raw WHERE pos>0")
db.execute("DROP TABLE raw")
db.commit()
count = db.execute("SELECT count(*) FROM stress").fetchone()[0]
assert count > 1000000, count
db.execute("VACUUM")
db.close()
print(f"Prepared {count:,} Ukrainian stress entries")
