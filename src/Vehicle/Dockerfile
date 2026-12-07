# Build context: the repository root. Multi-stage: SDK to publish, chiseled runtime (non-root, no shell) to run.
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src
COPY src/Vehicle/Vehicle.csproj src/Vehicle/
RUN dotnet restore src/Vehicle/Vehicle.csproj
COPY src/Vehicle/ src/Vehicle/
RUN dotnet publish src/Vehicle/Vehicle.csproj -c Release -o /app --no-restore

# -extra: the chiseled image plus ICU and time-zone data. Microsoft.Data.SqlClient refuses to run without ICU
# ("Globalization Invariant Mode is not supported"), which the plain chiseled image does not have.
FROM mcr.microsoft.com/dotnet/aspnet:10.0-noble-chiseled-extra
WORKDIR /app
COPY --from=build /app .
USER $APP_UID
ENTRYPOINT ["dotnet", "Vehicle.dll"]
