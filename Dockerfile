# syntax=docker/dockerfile:1
# check=skip=FromPlatformFlagConstDisallowed
ARG PYTHON_IMAGE=public.ecr.aws/docker/library/python:3.13.18-slim-bookworm@sha256:f0fa218d5b06f9b9235024fa061cde2cb141f726de52134471053d2d9b5324a3

FROM --platform=linux/amd64 ${PYTHON_IMAGE} AS builder
ENV PYTHONDONTWRITEBYTECODE=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1
RUN python -m venv /opt/venv
ENV PATH=/opt/venv/bin:$PATH
WORKDIR /src
COPY requirements.txt .
RUN pip install --require-virtualenv -r requirements.txt

FROM builder AS test
COPY requirements-dev.txt .
RUN pip install --require-virtualenv -r requirements-dev.txt
COPY app/ app/
COPY pytest.ini .
COPY tests/ tests/
RUN python -m pytest -q -p no:cacheprovider

FROM --platform=linux/amd64 ${PYTHON_IMAGE} AS runtime
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PORT=8080 \
    PATH=/opt/venv/bin:$PATH
RUN groupadd --system --gid 10001 app \
 && useradd --system --uid 10001 --gid 10001 --no-create-home --shell /usr/sbin/nologin app
COPY --from=builder /opt/venv /opt/venv
WORKDIR /srv
COPY app/ app/
# SHA corto del commit; publish.sh lo pasa con --build-arg. Va al final para no invalidar la caché.
ARG APP_VERSION=dev
ENV APP_VERSION=${APP_VERSION}
USER 10001:10001
EXPOSE 8080
CMD ["python", "-m", "app"]
