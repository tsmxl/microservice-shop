FROM python:3.12.9-slim-bookworm

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

WORKDIR /app

COPY services/log-shipper/app ./app

CMD ["python", "-u", "-m", "app.main"]
