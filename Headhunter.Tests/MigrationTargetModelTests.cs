using Headhunter.Database;
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Infrastructure;
using Microsoft.EntityFrameworkCore.Metadata;
using Microsoft.EntityFrameworkCore.Migrations;
using Microsoft.EntityFrameworkCore.Storage;

namespace Headhunter.Tests;

/// <summary>
/// Each Postgres migration's target model (its Designer file) is the schema the migrations up to it make, and the last
/// one is the model snapshot. EF Core builds SQL from these models and `dotnet ef migrations remove` rebuilds the
/// snapshot from the one before, so a wrong or missing one goes unnoticed until then.
/// </summary>
public class MigrationTargetModelTests
{
    /// <summary>
    /// Indexes the migrations make with raw SQL (PrefixIndexes, PrefixIndexesCovering): expression indexes EF cannot
    /// model, so no target model has them.
    /// </summary>
    private static readonly string[] RawSqlIndexes =
    [
        "IX_Voters_FIRST_NAME_Prefix", "IX_Voters_MIDDLE_NAME_Prefix", "IX_Voters_LAST_NAME_Prefix",
        "IX_Addresses_CITY_Prefix", "IX_Addresses_FullStreetAddress_Prefix", "IX_Addresses_STREET_NAME_Prefix",
        "IX_Addresses_CITY_ID", "IX_Voters_YEAR_OF_BIRTH_AddressID",
    ];

    [SetUp]
    public void PostgresOnly()
    {
        // The SQL Server migrations all come from the EF tool; the schema query below is Postgres's.
        if (DatabaseFixture.Provider != DatabaseProvider.Postgres) Assert.Ignore("Checks the Postgres migrations.");
    }

    private static HeadhunterContext NewDatabase(string name)
    {
        var connection = new Npgsql.NpgsqlConnectionStringBuilder(DatabaseFixture.ConnectionString)
        {
            Database = name + "_" + Guid.NewGuid().ToString("N"),
        }.ConnectionString;
        var builder = new DbContextOptionsBuilder<HeadhunterContext>();
        builder.UseHeadhunterDatabase(DatabaseProvider.Postgres, connection);
        return new HeadhunterContext(builder.Options);
    }

    private static IRelationalModel Relational(DbContext db, IModel model) =>
        db.GetService<IModelRuntimeInitializer>().Initialize(model).GetRelationalModel();

    /// <summary>The migrations by id, in the order EF applies them.</summary>
    private static List<(string Id, Migration Migration)> Migrations(DbContext db)
    {
        var assembly = db.GetService<IMigrationsAssembly>();
        return assembly.Migrations.Keys.Order(StringComparer.Ordinal)
            .Select(id => (id, assembly.CreateMigration(assembly.Migrations[id], db.Database.ProviderName ?? "")))
            .ToList();
    }

    [Test]
    public void TheLastMigrationsTargetModel_IsTheSnapshot_AndTheModel()
    {
        using var db = NewDatabase("target_model");
        var differ = db.GetService<IMigrationsModelDiffer>();
        var last = Relational(db, Migrations(db)[^1].Migration.TargetModel!);
        var snapshot = db.GetService<IMigrationsAssembly>().ModelSnapshot?.Model
            ?? throw new InvalidOperationException("There is no model snapshot.");

        Assert.Multiple(() =>
        {
            Assert.That(differ.GetDifferences(last, Relational(db, snapshot)), Is.Empty, "the snapshot");
            Assert.That(differ.GetDifferences(last, db.GetService<IDesignTimeModel>().Model.GetRelationalModel()), Is.Empty,
                "the model");
        });
    }

    [Test]
    public void EveryMigrationHasATargetModel()
    {
        using var db = NewDatabase("target_model");

        var empty = Migrations(db).Where(m => m.Migration.TargetModel?.GetEntityTypes().Any() != true).Select(m => m.Id);

        Assert.That(empty, Is.Empty, "a migration without a Designer file has an empty target model");
    }

    [Test]
    public async Task EachMigrationsTargetModel_IsTheSchemaTheMigrationsUpToItMake()
    {
        await using var migrated = NewDatabase("target_model_migrated");
        var migrator = migrated.GetService<IMigrator>();
        var mismatches = new List<string>();
        foreach (var (id, migration) in Migrations(migrated))
        {
            await migrator.MigrateAsync(id);
            await using var created = NewDatabase("target_model_created");
            await CreateFromModelAsync(created, migration.TargetModel!);

            var (have, want) = (await SchemaAsync(migrated), await SchemaAsync(created));
            if (!have.SetEquals(want))
            {
                mismatches.Add($"{id}: migrations make but its model lacks [{string.Join("; ", have.Except(want))}], "
                    + $"its model has but migrations don't make [{string.Join("; ", want.Except(have))}]");
            }
            await created.Database.EnsureDeletedAsync();
        }
        var indexes = await migrated.Database.SqlQueryRaw<string>(
            "SELECT indexname AS \"Value\" FROM pg_indexes WHERE schemaname = 'public'").ToListAsync();
        // Undoing every migration needs each one's previous target model to write its SQL.
        var down = migrator.GenerateScript(Migrations(migrated)[^1].Id, Migration.InitialDatabase);
        await migrated.Database.EnsureDeletedAsync();

        Assert.Multiple(() =>
        {
            Assert.That(mismatches, Is.Empty);
            Assert.That(indexes, Is.SupersetOf(RawSqlIndexes), "the raw SQL indexes the comparison leaves out");
            Assert.That(down, Does.Contain("DROP TABLE"));
        });
    }

    /// <summary>Creates the schema of a migration's target model the way EF creates a database from a model.</summary>
    private static async Task CreateFromModelAsync(HeadhunterContext db, IModel targetModel)
    {
        await db.GetService<IRelationalDatabaseCreator>().CreateAsync();
        var model = db.GetService<IModelRuntimeInitializer>().Initialize(targetModel);
        var operations = db.GetService<IMigrationsModelDiffer>().GetDifferences(null, model.GetRelationalModel());
        var commands = db.GetService<IMigrationsSqlGenerator>().Generate(operations, model);
        await db.GetService<IMigrationCommandExecutor>().ExecuteNonQueryAsync(commands, db.GetService<IRelationalConnection>());
    }

    /// <summary>
    /// Columns (type, length, collation, nullability, identity), indexes and constraints of the public tables, without
    /// <see cref="RawSqlIndexes"/>. Not column order or defaults: a column added later goes last, and keeps the default
    /// its migration filled the existing rows with.
    /// </summary>
    private static async Task<HashSet<string>> SchemaAsync(HeadhunterContext db)
    {
        var rows = await db.Database.SqlQueryRaw<string>("""
            SELECT 'column ' || table_name || '.' || column_name || ' ' || udt_name
                   || coalesce('(' || character_maximum_length || ')', '')
                   || coalesce('(' || numeric_precision || ',' || numeric_scale || ')', '')
                   || coalesce(' collate ' || collation_name, '')
                   || ' null=' || is_nullable || ' identity=' || is_identity AS "Value"
            FROM information_schema.columns
            WHERE table_schema = 'public' AND table_name <> '__EFMigrationsHistory'
            UNION ALL
            SELECT 'index ' || indexdef FROM pg_indexes
            WHERE schemaname = 'public' AND tablename <> '__EFMigrationsHistory' AND indexname::text <> ALL ({0})
            UNION ALL
            SELECT 'constraint ' || c.conrelid::regclass::text || ' ' || c.conname || ' ' || pg_get_constraintdef(c.oid)
            FROM pg_constraint c JOIN pg_namespace n ON n.oid = c.connamespace
            WHERE n.nspname = 'public' AND c.conrelid <> 0 AND c.conrelid::regclass::text <> '"__EFMigrationsHistory"'
            """, new object[] { RawSqlIndexes }).ToListAsync();
        return rows.ToHashSet(StringComparer.Ordinal);
    }
}
