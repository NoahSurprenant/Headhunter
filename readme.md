Building docker image:  
docker build . -f Headhunter.API/Dockerfile -t headhunter  

Saving docker image:  
docker save headhunter -o headhunter.tar  

Adding a migration (one per provider; the model is shared):  
`dotnet ef migrations add <Name> --project Headhunter.Database` (SQL Server)  
`dotnet ef migrations add <Name> --project Headhunter.Migrations.Postgres` (PostgreSQL)  

Migrations: only `dotnet ef migrations add` (above) makes them. Commit the three files it writes for each provider
(`<id>_<Name>.cs`, `<id>_<Name>.Designer.cs` and the updated `HeadhunterContextModelSnapshot.cs`). You may edit the
generated `Up` and `Down` bodies (`migrationBuilder.Sql` for indexes EF cannot model, say), but never write a migration
file, its Designer file or its id by hand: the id is the UTC time the tool ran, EF applies migrations in id order and
remembers each applied id, and the Designer file holds the target model `dotnet ef migrations remove` restores the
snapshot from. Never edit or rename a migration that is on master; add a new one.  
The "Migrations made by the EF tool" check (`scripts/check-migrations.mjs`; its tests:
`node --test scripts/check-migrations.test.mjs`) fails a pull request when a migration added since the merge base has
no Designer file, has an id dated more than an hour after the commit that added it, or sorts before an existing
migration, and when an existing migration is gone. Migrations already on master are not checked. To run it before each
commit too: `git config core.hooksPath .githooks`  

Design-time connection string: `dotnet ef` and the migrations bundles read `ConnectionStrings:Headhunter` from
`appsettings.json`, then user secrets, then the environment. Both migration projects share one user-secrets id, so
a stored secret holds one provider's string. Give each command its own through the environment instead:  
`ConnectionStrings__Headhunter='Server=localhost;Database=Headhunter;User Id=sa;Password=...;TrustServerCertificate=True' dotnet ef database update --project Headhunter.Database`  
`ConnectionStrings__Headhunter='Host=localhost;Database=headhunter;Username=postgres;Password=...' dotnet ef database update --project Headhunter.Migrations.Postgres`  

Copying a database to the other provider: `/app/convert` in the image (project `Headhunter.Convert`). It takes
`Source__Provider`, `Source__ConnectionString`, `Target__Provider`, `Target__ConnectionString`, migrates the target,
refuses one that already has rows, and copies in one transaction, checking row counts before it commits.

Loading the state's files: `dotnet /app/import/Headhunter.CSVDump.dll` in the image, with `Database__Provider`, `ConnectionStrings__Headhunter` and `CSVPath` (the registration list, CSV or zip). With `Import=History`, `CSVPath` is the vote history file (CSV or zip) and `CodesPath` the state's code files (directory or the "Informational Documents" zip).
