# syntax=docker/dockerfile:1
# The sandbox's own Python is 3.14: debugpy is built for it.
FROM python:3.14-slim AS build
RUN pip install --no-cache-dir --target /out/debugpy debugpy \
    && pip install --no-cache-dir --target /out/basedpyright basedpyright \
    && pip install --no-cache-dir --target /out/ruff ruff

FROM scratch
# Outside the agent's home, whose .cache other tools must still be able to create.
COPY --from=build /out/debugpy /usr/local/lib/ai-studio/debugpy
# The language server: basedpyright, with the Node it runs on in its own wheel.
COPY --from=build /out/basedpyright /usr/local/lib/ai-studio/basedpyright
# Ruff, a linter AI Studio runs beside the language server.
COPY --from=build /out/ruff/bin/ruff /usr/local/bin/ruff
COPY --chmod=755 <<'SCRIPT' /usr/local/bin/basedpyright-langserver
#!/bin/sh
PYTHONPATH=/usr/local/lib/ai-studio/basedpyright exec python3 -c 'import sys; from basedpyright.langserver import main; sys.exit(main())' "$@"
SCRIPT
