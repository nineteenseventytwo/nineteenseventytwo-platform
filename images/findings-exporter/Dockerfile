# findings-exporter - see README.md. A static Go binary on distroless: no shell, no package
# manager, nothing for the weekly scan to find except the binary and the CA
# bundle. Both stages pinned by digest, like every image here.
FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS build
WORKDIR /src
COPY . .
RUN go vet ./... && go test ./... \
 && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/findings-exporter .

FROM gcr.io/distroless/static-debian13:nonroot@sha256:18f4cc26c9ffa7f20a359298be7deadac5c607c8e03a02b8119f1a5fc2f82c99
COPY --from=build /out/findings-exporter /findings-exporter
# distroless's nonroot user. Numeric, so the Deployment's runAsNonRoot can
# verify it without reading /etc/passwd.
USER 65532:65532
EXPOSE 8080
# Kubernetes ignores HEALTHCHECK; the Deployment's probes on /healthz are the
# check. Stated explicitly so the scanner reads it as a decision.
HEALTHCHECK NONE
ENTRYPOINT ["/findings-exporter"]
