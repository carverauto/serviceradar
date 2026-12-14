"""The list of database migrations a release ships, one version per line."""

def _schema_migrations_impl(ctx):
    versions = {}
    for file in ctx.files.migrations:
        version = file.basename.split("_")[0]
        if len(version) != 14 or not version.isdigit():
            fail("migration %s does not start with a 14-digit version" % file.short_path)
        if version in versions:
            fail("migrations %s and %s share a version" % (versions[version], file.short_path))
        versions[version] = file.short_path

    output = ctx.actions.declare_file(ctx.attr.name)
    ctx.actions.write(output, "".join([v + "\n" for v in sorted(versions)]))
    return [DefaultInfo(files = depset([output]))]

schema_migrations = rule(
    implementation = _schema_migrations_impl,
    doc = "Writes the versions of the given Ecto migration files, sorted, one per line.",
    attrs = {
        "migrations": attr.label_list(allow_files = [".exs"], mandatory = True),
    },
)
