# Fake listener for ScoutUITests (run: SCOUT_DB=$(mktemp) python3 ios/ScoutUITests/fake_listener.py). Test listener: real listener.py HTTP + SQLite, fake Claude that takes DELAY seconds.
import os, sys, tempfile, time
os.environ.setdefault("SCOUT_PENDING", os.path.join(tempfile.mkdtemp(), "pending.json"))  # never the real confirm queue
sys.path.insert(0, os.path.expanduser("~/Projects/scout-app/listener"))
import listener
DELAY = float(os.environ.get("DELAY", "12"))
LONG = "\n\n".join(f"Paragraph {i}: " + "this is a long answer that keeps going so the reply is taller than the screen. " * 4 for i in range(1, 9))
MD = "Battery is at 85% and CPU at 12%.\n\nTop nudges:\n- Revisit SupaBaseFolder\n- Pick a Swift Student Challenge idea\n\n1. First\n2. Second\n\n**Bold** and `code`."
# %s = last word of the question, so a test can find its own reply among older runs
QUESTION = 'Which day works? %s\nSCOUT {"kind":"question","options":["Tomorrow %s","Friday %s"]}'
OPEN_Q = 'What should the email say? %s\nSCOUT {"kind":"question","options":[]}'
CONFIRM = ('I\'ll email Sam the meeting notes.\nSCOUT {"kind":"confirm","summary":"Email Sam the meeting notes %s",'
           '"task":"Email the notes to Sam"}')
def fake(q, mode, sid):
    time.sleep(DELAY)
    l = q.lower()
    a = (f"Done: {q.split(': ', 1)[-1]}" if mode == "confirmed" else CONFIRM % q.split()[-1] if "test confirm" in l
         else OPEN_Q % q.split()[-1] if "test open question" in l else QUESTION % ((q.split()[-1],) * 3) if "test question" in l
         else 'Fake answer via three models\nSCOUT {"kind":"answer","via":["sonnet","neon","qwen3"]}' if "test via" in l
         else LONG if "long" in l else MD if "md" in l else f"Fake answer to: {q}")
    return {"answer": a, "error": None, "session_id": sid or f"sess-{int(time.time())}", "ms": int(DELAY*1000),
            "ok": 1, "model": "fake", "cost_usd": 0}
s = listener.serve("127.0.0.1", 8091, "tok", fake)
print("test listener on 8091 db", listener.DB, flush=True)
s.serve_forever()
