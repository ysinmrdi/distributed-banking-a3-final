FROM python:3.12-slim

ARG PIP_INDEX_URL=https://pypi.org/simple
ARG APP_VERSION=1.0.0

LABEL org.opencontainers.image.title="Distributed Banking Assignment 3" \
      org.opencontainers.image.description="Banking API, Gateway and 2PC Coordinator application image" \
      org.opencontainers.image.version="${APP_VERSION}"

WORKDIR /app

ENV PYTHONDONTWRITEBYTECODE=1
ENV PYTHONUNBUFFERED=1

COPY requirements.txt .

RUN pip install --no-cache-dir --index-url "${PIP_INDEX_URL}" -r requirements.txt

COPY banking/ ./banking/
COPY gateway/ ./gateway/
COPY coordinator/ ./coordinator/

RUN python -m compileall -q banking gateway coordinator

EXPOSE 8000

CMD ["uvicorn", "banking.app:app", "--host", "0.0.0.0", "--port", "8000"]
