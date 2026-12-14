"""A manifest packager using the shared runfiles grouping aspect."""

load("@rules_runfiles_group//runfiles_group:packager.bzl", "packager")

def _short_path(file):
    return file.short_path

def _fake_package_impl(ctx):
    plan = packager.plan(
        ctx,
        ctx.attr.binary,
        max_groups = ctx.attr.max_groups if ctx.attr.max_groups >= 0 else None,
    )
    if ctx.attr.max_groups >= 0 and len(plan.outputs) > ctx.attr.max_groups:
        # This format accepts excess outputs. Other packagers may need to fail.
        # buildifier: disable=print
        print("{}: requested at most {} groups, kept {}. See the runfiles_groups report.".format(
            ctx.label,
            ctx.attr.max_groups,
            len(plan.outputs),
        ))

    # Keep nested sets until execution instead of retaining a string per path.
    args = ctx.actions.args()
    args.set_param_file_format("multiline")
    output_groups = {}
    for output in plan.outputs:
        files = packager.files(output)
        output_groups[output.name] = files
        args.add_all(
            files,
            before_each = "{}\t{}".format(output.kind, output.name),
            map_each = _short_path,
            expand_directories = False,
        )

    manifest = ctx.actions.declare_file(ctx.label.name + ".manifest")
    ctx.actions.write(manifest, args)

    # A producer may already use the report's output group name.
    output_groups["runfiles_groups"] = depset(
        [packager.write_report(ctx, plan)],
        transitive = [output_groups["runfiles_groups"]] if "runfiles_groups" in output_groups else [],
    )
    return [
        DefaultInfo(files = depset([manifest])),
        OutputGroupInfo(**output_groups),
    ]

fake_package = rule(
    implementation = _fake_package_impl,
    attrs = packager.with_policy({
        "max_groups": attr.int(default = -1, doc = "Soft group limit. Negative values leave groups unlimited."),
        "binary": attr.label(mandatory = True, aspects = [packager.aspect]),
    }),
)
