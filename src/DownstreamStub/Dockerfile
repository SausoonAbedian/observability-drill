# Build context: the repository root. Multi-stage: SDK to publish, chiseled runtime (non-root, no shell) to run.
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src
COPY src/DownstreamStub/DownstreamStub.csproj src/DownstreamStub/
RUN dotnet restore src/DownstreamStub/DownstreamStub.csproj
COPY src/DownstreamStub/ src/DownstreamStub/
RUN dotnet publish src/DownstreamStub/DownstreamStub.csproj -c Release -o /app --no-restore

FROM mcr.microsoft.com/dotnet/aspnet:10.0-noble-chiseled
WORKDIR /app
COPY --from=build /app .
USER $APP_UID
ENTRYPOINT ["dotnet", "DownstreamStub.dll"]
