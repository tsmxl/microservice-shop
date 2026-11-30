FROM python:3.12.9-slim-bookworm

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

WORKDIR /app

RUN groupadd --system --gid 10001 app \
    && useradd --system --no-log-init --uid 10001 --gid 10001 --no-create-home --home-dir /app app

COPY services/siem-alerter/app ./app

USER 10001:10001
EXPOSE 5050
CMD ["python", "-u", "-m", "app.main"]
