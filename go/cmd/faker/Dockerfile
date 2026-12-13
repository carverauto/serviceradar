# Base images are pinned by the digest of their multi-arch index. A daily job reports when
# Docker Hub's tag moves; bump the digest then (`crane digest docker.io/library/<image>:<tag>`).
#
# Build stage
FROM golang:1.27.5-alpine3.24@sha256:b06f2e2c1335c73a9a528db388690cf5190e2d93d1352bfe962ddd2cfc21b968 AS builder

RUN apk add --no-cache git

WORKDIR /app

# Copy go mod files
COPY go.mod go.sum ./
RUN go mod download

# Copy source
COPY . .

# Build the faker service
RUN CGO_ENABLED=0 GOOS=linux go build -o faker ./go/cmd/faker

# Final stage
FROM alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf

RUN apk --no-cache add ca-certificates wget

# Non-root user, uid/gid 10001 as in the Bazel-built images
RUN addgroup -g 10001 -S serviceradar \
    && adduser -S -D -H -u 10001 -G serviceradar serviceradar

# Data directories: /var/lib/serviceradar/faker is the default storage.data_dir
RUN mkdir -p /data /var/lib/serviceradar/faker \
    && chown -R 10001:10001 /data /var/lib/serviceradar

# Copy the binary from builder
COPY --from=builder /app/faker /usr/local/bin/faker

USER 10001:10001

WORKDIR /var/lib/serviceradar

# Expose port
EXPOSE 8080

# Run the faker service
CMD ["/usr/local/bin/faker"]
