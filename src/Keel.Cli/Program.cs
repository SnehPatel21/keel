using System.Security.Cryptography;
using Keel.Attestation;
using Npgsql;

namespace Keel.Cli;

/// <summary>
/// keel — operational CLI.
///
///   keel keygen     --out DIR
///   keel checkpoint --tenant UUID --key priv.pem
///   keel verify     --tenant UUID [--pubkey pub.pem] [--from N] [--to N]
///
/// Deliberately hand-rolled argument parsing rather than System.CommandLine:
/// this ships inside an on-prem artifact with a multi-year support window, and
/// a preview-versioned dependency in the verification path is a liability out
/// of proportion to the convenience.
/// </summary>
public static class Program
{
    public static async Task<int> Main(string[] args)
    {
        try
        {
            return args.FirstOrDefault() switch
            {
                "keygen"     => Keygen(Args(args)),
                "checkpoint" => await CheckpointAsync(Args(args)),
                "verify"     => await VerifyAsync(Args(args)),
                "validate"   => Validate(Args(args)),
                "diff"       => Diff(Args(args)),
                "apply"      => await ApplyAsync(Args(args)),
                "promote"    => await PromoteAsync(Args(args)),
                "export"     => await ExportAsync(Args(args)),
                "replay"     => await ReplayAsync(args),
                "verify-bundle" => VerifyBundle(Args(args)),
                "--help" or "-h" or "help" or null => Usage(0),
                _ => Usage(2, $"Unknown command '{args[0]}'.")
            };
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"error: {ex.Message}");
            return 1;
        }
    }

    // ---------------------------------------------------------------- args

    private static Dictionary<string, string> Args(string[] argv)
    {
        var d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        for (var i = 1; i < argv.Length; i++)
        {
            if (!argv[i].StartsWith("--")) throw new ArgumentException($"Unexpected argument '{argv[i]}'.");
            var key = argv[i][2..];
            if (i + 1 >= argv.Length || argv[i + 1].StartsWith("--"))
            {
                d[key] = "true";
            }
            else
            {
                d[key] = argv[++i];
            }
        }
        return d;
    }

    private static string Require(Dictionary<string, string> a, string key)
        => a.TryGetValue(key, out var v) ? v : throw new ArgumentException($"Missing required --{key}.");

    // ---------------------------------------------------------------- replay

    /// <summary>
    /// Takes argv rather than the parsed dictionary because --set repeats:
    /// `--set actionHi=10.2 --set alertHi=9.8`. Args() keeps one value per
    /// key, which would silently drop all but the last — and silently
    /// replaying half a proposal is worse than refusing to.
    /// </summary>
    private static async Task<int> ReplayAsync(string[] argv)
    {
        var a = Args(argv);
        var tenant = Guid.Parse(Require(a, "tenant"));
        var code   = Require(a, "param");

        var sets = new List<string>();
        for (var i = 1; i < argv.Length - 1; i++)
            if (string.Equals(argv[i], "--set", StringComparison.OrdinalIgnoreCase))
                sets.Add(argv[i + 1]);

        if (sets.Count == 0)
            throw new ArgumentException(
                "Nothing to replay. Give at least one --set, e.g. --set actionHi=10.2");

        var proposed = ReplayCommand.ParseSets(sets);

        // --over=2026-05-01..2026-07-31, or explicit --from/--to.
        DateTimeOffset from, to;
        if (a.TryGetValue("over", out var over))
        {
            var parts = over.Split("..", StringSplitOptions.TrimEntries);
            if (parts.Length != 2)
                throw new ArgumentException("--over expects FROM..TO, e.g. 2026-05-01..2026-08-01");
            from = DateTimeOffset.Parse(parts[0]);
            // A date names a day, and a range of days includes the last one.
            to = parts[1].Length == 10
                ? DateTimeOffset.Parse(parts[1]).AddDays(1)
                : DateTimeOffset.Parse(parts[1]);
        }
        else
        {
            from = DateTimeOffset.Parse(Require(a, "from"));
            to   = DateTimeOffset.Parse(Require(a, "to"));
        }

        await using var ds = DataSource(a);
        await using var conn = await ds.OpenConnectionAsync();
        await using var tx = await conn.BeginTransactionAsync();
        await SetTenantAsync(conn, tenant);

        var rc = await ReplayCommand.RunAsync(conn, tx, code, from, to, proposed,
                                              a.GetValueOrDefault("asset"));
        await tx.RollbackAsync();   // read-only; nothing to commit
        return rc;
    }

    private static int Usage(int code, string? message = null)
    {
        if (message is not null) Console.Error.WriteLine(message);
        Console.WriteLine("""
            keel - industrial operations logbook

              keel keygen     --out DIR
                  Generate a development ECDSA P-256 signing keypair.
                  Production keys belong in an HSM or key vault and are never exported.

              keel checkpoint --tenant UUID --key PRIVATE.pem
                  Chain any unchained audit events, cut a checkpoint over them,
                  and sign it.

              keel verify     --tenant UUID [--pubkey PUBLIC.pem] [--from N] [--to N]
                  Recompute the audit hash chain and verify checkpoint signatures.
                  Exit code 0 = intact, 3 = tampering detected.

              keel replay     --tenant UUID --param CODE --set LIMIT=VALUE
                              (--over FROM..TO | --from ISO --to ISO) [--asset CODE]
                  Replay a proposed limit change against what was actually
                  recorded. Both sides are recomputed: the baseline under
                  today's limits, the proposal under the proposed ones, so the
                  difference is attributable to the proposal alone.
                  Limits: lsl, usl, actionLo, actionHi, alertLo, alertHi.
                  e.g. keel replay --tenant U --param steam_pressure \
                                   --set actionHi=10.2 --over 2026-05-01..2026-07-31

              keel validate   [--config DIR]
                  Validate a config-as-code tree: schema, reference integrity,
                  limit nesting, and KeelExpr compilation against the template's
                  own parameter codes. Exit 0 = clean, 2 = errors.

              keel diff       --from DIR --to DIR
                  Semantic diff between two config trees. Reformatting produces
                  no diff; reordering parameters within a section does.
                  Exit 0 = identical, 1 = differences.

              keel apply      --tenant UUID --actor UUID [--config DIR] [--reason TEXT]
                  Apply configuration. Template changes land as DRAFT versions;
                  a published version is NEVER modified.

              keel promote    --tenant UUID --actor UUID --approver UUID
                              --template CODE [--effective-from ISO8601]
                  Publish the latest DRAFT. The approver must differ from the
                  author, enforced by a database constraint.

            Connection is read from PGHOST, PGPORT, PGUSER, PGPASSWORD, PGDATABASE,
            or from --conn.
            """);
        return code;
    }

    private static NpgsqlDataSource DataSource(Dictionary<string, string> a)
    {
        var conn = a.GetValueOrDefault("conn") ?? new NpgsqlConnectionStringBuilder
        {
            Host     = Environment.GetEnvironmentVariable("PGHOST")     ?? "localhost",
            Port     = int.TryParse(Environment.GetEnvironmentVariable("PGPORT"), out var p) ? p : 5432,
            Username = Environment.GetEnvironmentVariable("PGUSER")     ?? "keel_app",
            Password = Environment.GetEnvironmentVariable("PGPASSWORD"),
            Database = Environment.GetEnvironmentVariable("PGDATABASE") ?? "keel"
        }.ToString();

        return NpgsqlDataSource.Create(conn);
    }

    // -------------------------------------------------------------- keygen

    private static int Keygen(Dictionary<string, string> a)
    {
        var dir = Require(a, "out");
        Directory.CreateDirectory(dir);

        using var key = SigningKey.Create();
        var keyId = SigningKey.KeyId(key);

        var privPath = Path.Combine(dir, $"keel-signing-{keyId}.key.pem");
        var pubPath  = Path.Combine(dir, $"keel-signing-{keyId}.pub.pem");

        File.WriteAllText(privPath, key.ExportPkcs8PrivateKeyPem());
        File.WriteAllText(pubPath,  key.ExportSubjectPublicKeyInfoPem());

        Console.WriteLine($"algorithm : {SigningKey.Algorithm}");
        Console.WriteLine($"key id    : {keyId}");
        Console.WriteLine($"private   : {privPath}");
        Console.WriteLine($"public    : {pubPath}");
        Console.WriteLine();
        Console.WriteLine("This is a DEVELOPMENT key. A checkpoint signature is only meaningful");
        Console.WriteLine("if the database cannot produce one, so a production private key must");
        Console.WriteLine("live in an HSM or key vault that the database host cannot read.");
        return 0;
    }

    // ---------------------------------------------------------- checkpoint

    private static async Task<int> CheckpointAsync(Dictionary<string, string> a)
    {
        var tenant = Guid.Parse(Require(a, "tenant"));
        using var key = SigningKey.ImportPrivateKeyPem(File.ReadAllText(Require(a, "key")));
        var keyId = SigningKey.KeyId(key);

        await using var ds = DataSource(a);
        await using var conn = await ds.OpenConnectionAsync();
        await using var tx = await conn.BeginTransactionAsync();
        await SetTenantAsync(conn, tenant);

        // ::bigint is required: sum() over bigint yields numeric in PostgreSQL,
        // which Npgsql surfaces as decimal.
        await using (var chain = new NpgsqlCommand(
            "select coalesce(sum(chained),0)::bigint from keel.chain_audit_events();", conn, tx))
        {
            var chained = (long)(await chain.ExecuteScalarAsync() ?? 0L);
            Console.WriteLine($"chained {chained} new audit event(s)");
        }

        Guid id = default; long from = 0, to = 0, count = 0;
        string headHex = string.Empty; DateTime createdAt = default;
        var haveCheckpoint = false;

        await using (var cut = new NpgsqlCommand(
            "select id, from_ordinal, to_ordinal, event_count, encode(head_hash,'hex'), created_at " +
            "from keel.cut_audit_checkpoint(@t);", conn, tx))
        {
            cut.Parameters.AddWithValue("t", tenant);
            await using var r = await cut.ExecuteReaderAsync();
            if (await r.ReadAsync() && !await r.IsDBNullAsync(0))
            {
                id = r.GetGuid(0); from = r.GetInt64(1); to = r.GetInt64(2);
                count = r.GetInt64(3); headHex = r.GetString(4); createdAt = r.GetDateTime(5);
                haveCheckpoint = true;
            }
        }

        // Committing while the reader above is still open throws "a command is
        // already in progress", so the early exit happens only after the
        // reader's scope has closed.
        if (!haveCheckpoint)
        {
            Console.WriteLine("nothing new to checkpoint");
            await tx.CommitAsync();
            return 0;
        }

        var statement = new CheckpointStatement(
            tenant, from, to, count, headHex,
            new DateTimeOffset(DateTime.SpecifyKind(createdAt, DateTimeKind.Utc)));
        var built = statement.Build();

        // Cross-check: the database must be able to reproduce the exact bytes
        // being signed. If it cannot, a verifier reading from the database
        // would see this signature fail, so refuse to write it.
        await using (var check = new NpgsqlCommand(
            "select keel.checkpoint_statement(c) from keel.audit_checkpoint c where c.id = @id;", conn, tx))
        {
            check.Parameters.AddWithValue("id", id);
            var sqlStatement = (string?)await check.ExecuteScalarAsync();
            if (!string.Equals(sqlStatement, built, StringComparison.Ordinal))
            {
                throw new InvalidOperationException(
                    "Refusing to sign: the CLI and the database disagree on the checkpoint statement.\n" +
                    $"  cli: {Escape(built)}\n  sql: {Escape(sqlStatement ?? "<null>")}");
            }
        }

        var signature = SigningKey.Sign(key, statement);

        await using (var upd = new NpgsqlCommand(
            "update keel.audit_checkpoint set signature=@sig, signature_alg=@alg, signing_key_id=@kid, " +
            "signed_statement=@stmt, signed_at=now() where id=@id;", conn, tx))
        {
            upd.Parameters.AddWithValue("sig", signature);
            upd.Parameters.AddWithValue("alg", SigningKey.Algorithm);
            upd.Parameters.AddWithValue("kid", keyId);
            upd.Parameters.AddWithValue("stmt", built);
            upd.Parameters.AddWithValue("id", id);
            await upd.ExecuteNonQueryAsync();
        }

        await tx.CommitAsync();
        Console.WriteLine($"checkpoint {from}-{to} ({count} events) signed with key {keyId}");
        Console.WriteLine($"head hash  : {headHex}");
        return 0;
    }

    // -------------------------------------------------------------- verify

    private static async Task<int> VerifyAsync(Dictionary<string, string> a)
    {
        var tenant = Guid.Parse(Require(a, "tenant"));
        var from = long.TryParse(a.GetValueOrDefault("from"), out var f) ? f : 1L;
        long? to = long.TryParse(a.GetValueOrDefault("to"), out var t) ? t : null;

        ECDsa? pub = null;
        string? expectedKeyId = null;
        if (a.TryGetValue("pubkey", out var pubPath))
        {
            pub = SigningKey.ImportPublicKeyPem(File.ReadAllText(pubPath));
            expectedKeyId = SigningKey.KeyId(pub);
        }

        await using var ds = DataSource(a);
        await using var conn = await ds.OpenConnectionAsync();
        await using var tx = await conn.BeginTransactionAsync();
        await SetTenantAsync(conn, tenant);

        var problems = 0;

        // ---- 1. the hash chain itself
        await using (var cmd = new NpgsqlCommand(
            "select ok, problem, at_ordinal, at_event_id, events_checked " +
            "from keel.verify_audit_chain(@t, @from, @to);", conn, tx))
        {
            cmd.Parameters.AddWithValue("t", tenant);
            cmd.Parameters.AddWithValue("from", from);
            cmd.Parameters.AddWithValue("to", (object?)to ?? DBNull.Value);
            await using var r = await cmd.ExecuteReaderAsync();
            if (await r.ReadAsync())
            {
                var ok = r.GetBoolean(0);
                var checkedCount = r.GetInt64(4);
                if (ok)
                {
                    Console.WriteLine($"chain      : OK ({checkedCount} events verified)");
                }
                else
                {
                    problems++;
                    Console.WriteLine($"chain      : FAILED - {r.GetString(1)}");
                    Console.WriteLine($"             at ordinal {r.GetInt64(2)}" +
                                      (await r.IsDBNullAsync(3) ? "" : $", event {r.GetGuid(3)}"));
                }
            }
        }

        // ---- 2. checkpoint signatures
        var rows = new List<(long From, long To, string? Alg, string? KeyId, byte[]? Sig,
                             string? Signed, string Expected, string HeadHash, string? ActualHead)>();
        await using (var cmd = new NpgsqlCommand(
            "select from_ordinal, to_ordinal, signature_alg, signing_key_id, signature, " +
            "       signed_statement, expected_statement, head_hash_hex, actual_head_hash_hex " +
            "from keel.checkpoint_verification where tenant_id = @t order by from_ordinal;", conn, tx))
        {
            cmd.Parameters.AddWithValue("t", tenant);
            await using var r = await cmd.ExecuteReaderAsync();
            while (await r.ReadAsync())
            {
                rows.Add((
                    r.GetInt64(0), r.GetInt64(1),
                    await r.IsDBNullAsync(2) ? null : r.GetString(2),
                    await r.IsDBNullAsync(3) ? null : r.GetString(3),
                    await r.IsDBNullAsync(4) ? null : (byte[])r[4],
                    await r.IsDBNullAsync(5) ? null : r.GetString(5),
                    r.GetString(6),
                    r.GetString(7),
                    await r.IsDBNullAsync(8) ? null : r.GetString(8)));
            }
        }

        if (rows.Count == 0)
        {
            Console.WriteLine("checkpoints: none");
        }
        else
        {
            long? previousTo = null;
            foreach (var c in rows)
            {
                var label = $"{c.From}-{c.To}";

                if (previousTo is not null && c.From != previousTo + 1)
                {
                    problems++;
                    Console.WriteLine($"checkpoint {label}: FAILED - gap after ordinal {previousTo}");
                }
                previousTo = c.To;

                // The chain must still END on the hash this checkpoint
                // committed to. This is what defeats an attacker who edits an
                // event and recomputes every hash forward: the chain becomes
                // self-consistent again, and the old signature still verifies
                // its own statement, but the head has moved and they cannot
                // re-sign without the private key.
                if (c.ActualHead is null)
                {
                    problems++;
                    Console.WriteLine($"checkpoint {label}: FAILED - no chained event at ordinal {c.To}");
                    continue;
                }
                if (!string.Equals(c.ActualHead, c.HeadHash, StringComparison.OrdinalIgnoreCase))
                {
                    problems++;
                    Console.WriteLine($"checkpoint {label}: FAILED - chain head has moved");
                    Console.WriteLine($"             committed: {c.HeadHash}");
                    Console.WriteLine($"             actual:    {c.ActualHead}");
                    continue;
                }

                if (c.Sig is null) { Console.WriteLine($"checkpoint {label}: unsigned"); continue; }

                // The stored statement must agree with the row it describes,
                // otherwise a valid signature could be attached to altered
                // metadata.
                if (!string.Equals(c.Signed, c.Expected, StringComparison.Ordinal))
                {
                    problems++;
                    Console.WriteLine($"checkpoint {label}: FAILED - signed statement does not match the row");
                    continue;
                }

                if (pub is null)
                {
                    Console.WriteLine($"checkpoint {label}: signed by {c.KeyId} ({c.Alg}) - not checked, no --pubkey");
                    continue;
                }

                if (!string.Equals(c.Alg, SigningKey.Algorithm, StringComparison.Ordinal))
                {
                    problems++;
                    Console.WriteLine($"checkpoint {label}: FAILED - unsupported algorithm '{c.Alg}'");
                    continue;
                }

                if (!string.Equals(c.KeyId, expectedKeyId, StringComparison.Ordinal))
                {
                    problems++;
                    Console.WriteLine($"checkpoint {label}: FAILED - signed by key {c.KeyId}, " +
                                      $"but the supplied public key is {expectedKeyId}");
                    continue;
                }

                if (SigningKey.VerifyRawStatement(pub, c.Signed!, c.Sig))
                {
                    Console.WriteLine($"checkpoint {label}: OK (key {c.KeyId})");
                }
                else
                {
                    problems++;
                    Console.WriteLine($"checkpoint {label}: FAILED - signature does not verify");
                }
            }
        }

        pub?.Dispose();
        await tx.RollbackAsync();

        Console.WriteLine();
        if (problems == 0)
        {
            Console.WriteLine("VERIFIED: audit trail is intact.");
            return 0;
        }
        Console.WriteLine($"TAMPERING DETECTED: {problems} problem(s).");
        return 3;
    }

    // ------------------------------------------------------ config-as-code

    private static int Validate(Dictionary<string, string> a)
    {
        var dir = a.GetValueOrDefault("config") ?? "config";
        var set = Keel.Config.ConfigLoader.LoadDirectory(dir);
        var diags = Keel.Config.ConfigValidator.Validate(set);

        var errors = diags.Count(d => d.Severity == "ERROR");
        var warnings = diags.Count(d => d.Severity == "WARNING");

        foreach (var d in diags.OrderBy(d => d.Severity, StringComparer.Ordinal)
                               .ThenBy(d => d.ResourceRef, StringComparer.Ordinal))
            Console.WriteLine(d);

        Console.WriteLine();
        Console.WriteLine($"{set.Count} resource(s), {errors} error(s), {warnings} warning(s)");
        return errors > 0 ? 2 : 0;
    }

    private static int Diff(Dictionary<string, string> a)
    {
        var from = Keel.Config.ConfigLoader.LoadDirectory(Require(a, "from"));
        var to   = Keel.Config.ConfigLoader.LoadDirectory(Require(a, "to"));

        var changes = Keel.Config.ConfigDiff.Compare(from, to);
        var changed = changes.Where(c => c.Kind != Keel.Config.ChangeKind.Unchanged).ToList();

        foreach (var c in changed) Console.WriteLine(c);

        var unchanged = changes.Count - changed.Count;
        if (unchanged > 0) Console.WriteLine($"  = {unchanged} resource(s) unchanged");

        Console.WriteLine();
        Console.WriteLine(changed.Count == 0
            ? "No changes."
            : $"{changed.Count} resource(s) changed.");

        // Exit 1 signals "there are differences", the convention diff tools
        // use, so this composes in a shell pipeline or a CI gate.
        return changed.Count == 0 ? 0 : 1;
    }

    private static async Task<int> ApplyAsync(Dictionary<string, string> a)
    {
        var tenant = Guid.Parse(Require(a, "tenant"));
        var actor  = Guid.Parse(Require(a, "actor"));
        var dir    = a.GetValueOrDefault("config") ?? "config";
        var reason = a.GetValueOrDefault("reason");

        var set = Keel.Config.ConfigLoader.LoadDirectory(dir);
        var errors = Keel.Config.ConfigValidator.Validate(set)
                         .Where(d => d.Severity == "ERROR").ToList();
        if (errors.Count > 0)
        {
            foreach (var e in errors) Console.Error.WriteLine(e);
            Console.Error.WriteLine($"\nRefusing to apply: {errors.Count} validation error(s).");
            return 2;
        }

        await using var ds = DataSource(a);
        await using var conn = await ds.OpenConnectionAsync();
        await using var tx = await conn.BeginTransactionAsync();
        await SetContextAsync(conn, tenant, actor, a.GetValueOrDefault("actor-name") ?? "keel apply");

        var outcomes = await ConfigApply.ApplyAsync(conn, tx, set, tenant, actor, reason);
        await tx.CommitAsync();

        foreach (var o in outcomes)
            Console.WriteLine($"  {o.ResourceRef,-42} {o.Action}" +
                              (o.Detail is null ? "" : $"  ({o.Detail})"));

        Console.WriteLine();
        Console.WriteLine("Template changes land as DRAFT versions. Nothing is in force until");
        Console.WriteLine("`keel promote` publishes them with a distinct approver.");
        return 0;
    }

    private static async Task<int> PromoteAsync(Dictionary<string, string> a)
    {
        var tenant   = Guid.Parse(Require(a, "tenant"));
        var actor    = Guid.Parse(Require(a, "actor"));
        var approver = Guid.Parse(Require(a, "approver"));
        var code     = Require(a, "template");
        var from     = a.TryGetValue("effective-from", out var ef)
                     ? DateTimeOffset.Parse(ef) : DateTimeOffset.UtcNow;

        await using var ds = DataSource(a);
        await using var conn = await ds.OpenConnectionAsync();
        await using var tx = await conn.BeginTransactionAsync();
        await SetContextAsync(conn, tenant, actor, a.GetValueOrDefault("actor-name") ?? "keel promote");

        Guid versionId; int version;
        await using (var cmd = new NpgsqlCommand("""
            select v.id, v.version
              from keel.template_version v
              join keel.template t on t.id = v.template_id
             where t.code = @code and v.status = 'DRAFT'
             order by v.version desc limit 1;
            """, conn, tx))
        {
            cmd.Parameters.AddWithValue("code", code);
            await using var r = await cmd.ExecuteReaderAsync();
            if (!await r.ReadAsync())
            {
                Console.Error.WriteLine($"No DRAFT version of '{code}' to promote.");
                return 2;
            }
            versionId = r.GetGuid(0);
            version = r.GetInt32(1);
        }

        // IN_REVIEW then APPROVED then publish. The approver must differ from
        // the author -- enforced by a database constraint, so this cannot be
        // bypassed by calling the API directly instead of the CLI.
        await Exec(conn, tx, "update keel.template_version set status='IN_REVIEW' where id=@v",
                   ("v", versionId));
        await Exec(conn, tx,
            "update keel.template_version set status='APPROVED', approved_by=@a, approved_at=now() where id=@v",
            ("a", approver), ("v", versionId));

        await using (var cmd = new NpgsqlCommand(
            "select id from keel.publish_template_version(@v, @a, @f);", conn, tx))
        {
            cmd.Parameters.AddWithValue("v", versionId);
            cmd.Parameters.AddWithValue("a", approver);
            cmd.Parameters.AddWithValue("f", from.UtcDateTime);
            await cmd.ExecuteScalarAsync();
        }

        await tx.CommitAsync();
        Console.WriteLine($"{code} v{version} is EFFECTIVE from {from:u}, approved by {approver}.");
        return 0;
    }

    private static async Task<int> ExportAsync(Dictionary<string, string> a)
    {
        var tenant = Guid.Parse(Require(a, "tenant"));
        var from = DateTimeOffset.Parse(Require(a, "from"));
        var to   = DateTimeOffset.Parse(Require(a, "to"));
        var outPath = Require(a, "out");

        System.Security.Cryptography.ECDsa? key = null;
        string? keyId = null;
        if (a.TryGetValue("key", out var keyPath))
        {
            key = SigningKey.ImportPrivateKeyPem(File.ReadAllText(keyPath));
            keyId = SigningKey.KeyId(key);
        }

        await using var ds = DataSource(a);
        await using var conn = await ds.OpenConnectionAsync();

        // MUST run inside a transaction: SET LOCAL has no effect outside one,
        // so app.tenant_id would never be set, RLS would match nothing, and
        // the export would silently produce an EMPTY bundle that still
        // verified. A silently incomplete Inspection Export is the worst
        // failure this command has.
        await using var tx = await conn.BeginTransactionAsync();
        await SetContextAsync(conn, tenant,
            Guid.Parse(a.GetValueOrDefault("actor") ?? Guid.Empty.ToString()),
            a.GetValueOrDefault("actor-name") ?? "keel export");

        // Prove the context actually took effect. keel.current_tenant_id()
        // raises when unset, turning a silent empty export into a loud failure.
        await using (var check = new NpgsqlCommand("select keel.current_tenant_id();", conn, tx))
            await check.ExecuteScalarAsync();

        try
        {
            var rc = await ExportCommands.ExportAsync(conn, tx, tenant, from, to, outPath, key, keyId,
                a.GetValueOrDefault("actor-name") ?? "keel export");
            await tx.RollbackAsync();   // read-only; nothing to commit
            return rc;
        }
        finally
        {
            key?.Dispose();
        }
    }

    /// <summary>
    /// Verifies a bundle with NO database connection. This command must keep
    /// working on a machine that has never seen the system that produced the
    /// export — that is the whole point of it.
    /// </summary>
    private static int VerifyBundle(Dictionary<string, string> a)
    {
        var path = Require(a, "bundle");
        var pubPem = a.TryGetValue("pubkey", out var p) ? File.ReadAllText(p) : null;

        var findings = Keel.Export.BundleVerifier.Verify(path, pubPem);

        foreach (var f in findings.OrderBy(f => f.Severity, StringComparer.Ordinal))
            Console.WriteLine($"  {f.Severity,-7} {f.Check,-18} {f.Message}");

        var errors = findings.Count(f => f.Severity == "ERROR");
        Console.WriteLine();
        if (errors == 0)
        {
            Console.WriteLine("BUNDLE INTACT.");
            return 0;
        }
        Console.WriteLine($"BUNDLE FAILED VERIFICATION: {errors} problem(s). Do not rely on this copy.");
        return 3;
    }

    private static async Task Exec(NpgsqlConnection c, NpgsqlTransaction tx,
                                   string sql, params (string, object)[] ps)
    {
        await using var cmd = new NpgsqlCommand(sql, c, tx);
        foreach (var (n, v) in ps) cmd.Parameters.AddWithValue(n, v);
        await cmd.ExecuteNonQueryAsync();
    }

    private static async Task SetContextAsync(NpgsqlConnection conn, Guid tenant, Guid actor, string name)
    {
        await using var cmd = new NpgsqlCommand("""
            select set_config('app.tenant_id', @t, true),
                   set_config('app.actor_id', @a, true),
                   set_config('app.actor_printed_name', @n, true),
                   set_config('app.source', 'CLI', true);
            """, conn);
        cmd.Parameters.AddWithValue("t", tenant.ToString());
        cmd.Parameters.AddWithValue("a", actor.ToString());
        cmd.Parameters.AddWithValue("n", name);
        await cmd.ExecuteNonQueryAsync();
    }

    // --------------------------------------------------------------- utils

    private static async Task SetTenantAsync(NpgsqlConnection conn, Guid tenant)
    {
        // set_config with is_local = true, i.e. SET LOCAL. A session-level GUC
        // would survive the connection being returned to the pool and handed
        // to another tenant's request.
        await using var cmd = new NpgsqlCommand("select set_config('app.tenant_id', @t, true);", conn);
        cmd.Parameters.AddWithValue("t", tenant.ToString());
        await cmd.ExecuteNonQueryAsync();
    }

    private static string Escape(string s) => s.Replace("", "<RS>");
}
