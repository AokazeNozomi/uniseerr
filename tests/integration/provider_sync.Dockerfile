ARG IMAGE_TAG=smoke-amd64
FROM inkarr:${IMAGE_TAG} AS books
FROM uniseerr:${IMAGE_TAG} AS portal
FROM phonarr:${IMAGE_TAG}
COPY --from=books /app/ /inkarr/
COPY --from=portal /app/ /uniseerr/
COPY provider_sync_smoke.py /test.py
COPY provider_sync_smoke.py originals_smoke.py interrupt_smoke.py /tests/
ENTRYPOINT ["/usr/bin/python3", "-I", "-B", "/test.py"]
