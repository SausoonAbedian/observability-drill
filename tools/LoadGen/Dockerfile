# Build context: the repository root. Multi-stage: SDK to publish, chiseled runtime (non-root, no shell) to run.
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src
COPY tools/LoadGen/LoadGen.csproj tools/LoadGen/
RUN dotnet restore tools/LoadGen/LoadGen.csproj
COPY tools/LoadGen/ tools/LoadGen/
RUN dotnet publish tools/LoadGen/LoadGen.csproj -c Release -o /app --no-restore

FROM mcr.microsoft.com/dotnet/runtime:10.0-noble-chiseled
WORKDIR /app
COPY --from=build /app .
USER $APP_UID
ENTRYPOINT ["dotnet", "LoadGen.dll"]
