# CloudOps Sentinel application image
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    DATA_DIR=/data

WORKDIR /srv

# Non-root runtime user; UID is fixed so the host can chown the bind-mounted data dir.
RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin sentinel \
    && mkdir -p /data && chown sentinel:sentinel /data

COPY requirements.txt .
RUN pip install -r requirements.txt

COPY main.py .

USER sentinel
EXPOSE 8000

# Liveness only: is the process serving? The deep /health check is run by the host
# health checker, which decides whether to restart (Docker alone never restarts on "unhealthy").
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
    CMD python -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8000/health/live', timeout=2).status == 200 else 1)"

CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000", "--workers", "1", "--no-access-log"]
