import os

from fastapi import FastAPI, Response

app = FastAPI()

TRACK = os.environ.get("TRACK", "unknown")
VERSION = os.environ.get("VERSION", "unknown")
BROKEN = os.environ.get("BROKEN", "false").lower() == "true"


@app.get("/")
def root(response: Response):
    if BROKEN:
        response.status_code = 500
        return {"error": "internal error"}
    return {"track": TRACK, "version": VERSION}


@app.get("/healthz")
def healthz():
    # Deliberately shallow: proves the process is up, nothing about business logic.
    # That gap is exactly why promotion can't rely on readiness alone -- see README.
    return {"status": "ok"}
