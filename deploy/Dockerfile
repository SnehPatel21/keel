# Keel console + sync API.
#
# Multi-stage: the SDK never reaches the customer's server, only the runtime
# and the published output. That matters beyond image size — a build toolchain
# on a production host is a larger attack surface and one more thing their
# security review has to ask about.

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src

# global.json pins the SDK feature band. Copied first and on its own so a
# change to it busts the cache here rather than after the restore.
COPY global.json ./
COPY src/Keel.Api/Keel.Api.csproj src/Keel.Api/

# Restore before the source is copied, so editing a .cs file does not
# re-download every package.
RUN dotnet restore src/Keel.Api/Keel.Api.csproj

COPY src/Keel.Api/ src/Keel.Api/
RUN dotnet publish src/Keel.Api/Keel.Api.csproj \
        -c Release -o /app/publish \
        /p:UseAppHost=false

# ---------------------------------------------------------------------------
# Runtime
# ---------------------------------------------------------------------------
FROM mcr.microsoft.com/dotnet/aspnet:10.0 AS runtime
WORKDIR /app

# curl for the container healthcheck, and tzdata because the whole product is
# about local wall-clock time: a shift that starts at 22:00 in Asia/Kolkata is
# not a shift that starts at 16:30 UTC, and without the zone database the
# runtime cannot tell you which.
RUN apt-get update \
 && apt-get install -y --no-install-recommends curl tzdata \
 && rm -rf /var/lib/apt/lists/*

# Non-root. The image has nothing to write to disk — records go to Postgres —
# so there is no reason for it to run with rights it never uses.
RUN useradd --system --uid 10001 --create-home --shell /usr/sbin/nologin keel
USER 10001:10001

COPY --from=build --chown=10001:10001 /app/publish ./

ENV ASPNETCORE_URLS=http://+:8080 \
    ASPNETCORE_ENVIRONMENT=Production \
    DOTNET_gcServer=1

EXPOSE 8080

# The health endpoint opens a database connection, so a healthy container
# means the whole path works — not merely that a process is alive.
HEALTHCHECK --interval=20s --timeout=5s --start-period=30s --retries=5 \
  CMD curl -fsS http://127.0.0.1:8080/health || exit 1

ENTRYPOINT ["dotnet", "Keel.Api.dll"]
