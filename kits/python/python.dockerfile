# syntax=docker/dockerfile:1
# The sandbox's own Python is 3.14: debugpy is built for it.
FROM python:3.14-slim AS build
RUN pip install --no-cache-dir --target /out/debugpy debugpy

FROM scratch
# Outside the agent's home, whose .cache other tools must still be able to create.
COPY --from=build /out/debugpy /usr/local/lib/ai-studio/debugpy
