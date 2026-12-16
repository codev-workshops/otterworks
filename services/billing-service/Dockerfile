FROM python:3.12-slim

WORKDIR /app
COPY pyproject.toml uv.lock ./
RUN pip install --no-cache-dir uv==0.13.15 \
    && uv sync --locked --no-dev
ENV PATH="/app/.venv/bin:$PATH"
COPY app ./app
COPY db ./db
COPY scripts ./scripts

RUN useradd -r -u 1001 appuser && chown -R appuser:appuser /app
USER appuser

EXPOSE 8097
HEALTHCHECK --interval=10s --timeout=3s CMD python -c \
  "import urllib.request; urllib.request.urlopen('http://localhost:8097/health')"
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8097"]
