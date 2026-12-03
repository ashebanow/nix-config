# Mnemosyne MCP server — local-first AI agent memory.
# Single SQLite file, sub-millisecond, zero external dependencies.
#
# Usage:
#   podman build -t mnemosyne-memory -f containers/mnemosyne/Dockerfile .
#   podman run -v /var/lib/mnemosyne:/data -p 8000:8000 mnemosyne-memory
#
# MCP endpoint: http://localhost:8000/mcp (Streamable HTTP)
# Health:       http://localhost:8000/health

FROM python:3.12-slim

# Install only what's needed for the runtime
RUN apt-get update && apt-get install -y --no-install-recommends \
    curl \
    && rm -rf /var/lib/apt/lists/*

# Create non-root user
RUN useradd --create-home --shell /bin/bash mnemosyne

# Install mnemosyne with local embeddings (fastembed + bge-small-en-v1.5, ~800MB RAM)
#
# Every top-level package is pinned. mnemosyne 3.12.2 needs the mcp 1.x API; an
# unpinned rebuild on 2026-12-01 pulled mcp 2.3.0 and the server crashed at
# start ('Server' object has no attribute 'list_tools'). These are the versions
# of the image that ran without problems, except mnemosyne itself (below).
# Bump deliberately, and check each bump against the others.
#
# mnemosyne is 3.14.0, not 3.12.2: 3.12.2 enforces a stale FK from
# memory_embeddings to the legacy `memories` table, so every remember logged
# "embedding storage failed ... FOREIGN KEY constraint failed" and skipped the
# vec_working upsert (upstream mnemosyne#451, BOX-360). 3.14.0 drops the FK at
# startup. 3.15+ needs mcp 2.x, which the mcp pin rules out.
RUN pip install --no-cache-dir "mnemosyne-memory[embeddings]==3.14.0" \
    "mcp==1.28.1" "starlette==1.3.1" "sse-starlette==3.4.5" "uvicorn==0.51.0"

# Data directory for SQLite database
RUN mkdir -p /data && chown mnemosyne:mnemosyne /data

USER mnemosyne
WORKDIR /data
ENV MNEMOSYNE_DATA_DIR=/data

# MCP over Streamable HTTP (for remote access via Tailscale)
EXPOSE 8000
HEALTHCHECK --interval=30s --timeout=5s --retries=3 \
    CMD curl -sf http://localhost:8000/health || exit 1

ENTRYPOINT ["mnemosyne", "mcp", "--transport", "sse", "--host", "0.0.0.0", "--port", "8000"]
