# Build multi-etapes : compilation Go puis image minimale (~15 Mo)
FROM golang:1.26-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY main.go .
RUN CGO_ENABLED=0 go build -ldflags="-s -w" -o /free5gc-exporter .

FROM gcr.io/distroless/static-debian12
COPY --from=build /free5gc-exporter /free5gc-exporter
EXPOSE 9200
USER nonroot
ENTRYPOINT ["/free5gc-exporter"]
