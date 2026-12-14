"""Bzlmod module extension that downloads OpenTofu and provides `@tofu_toolchains`.

`rules_tofu` registers `@tofu_toolchains//:all` at the default OpenTofu
version automatically. Call the extension only when choosing a specific
version:

    tofu = use_extension("@rules_tofu//toolchain:extensions.bzl", "tofu")
    tofu.version(version = "1.12.0")
    use_repo(tofu, "tofu_toolchains")
"""

# Maintainer notes. One toolchain serves the whole build, so every
# `tofu.version` tag in the module graph has to collapse to one version, and
# the root module arbitrates:
#
#   1. Two or more tags in the root module: error. Asking for two versions is
#      a mistake in the root's own MODULE.bazel, not something to settle by
#      letting the last tag win.
#   2. Exactly one root tag: that version wins unconditionally. The root owns
#      the tool its builds run.
#   3. No root tag and all non-root requests agree: that version. A
#      dependency's explicit need is honoured rather than quietly replaced by
#      `DEFAULT_VERSION`.
#   4. No root tag and non-root requests disagree: error naming the versions
#      and the modules that asked for them. One global toolchain can't
#      satisfy both, and picking one silently would bury the disagreement.
#   5. No tags anywhere: `DEFAULT_VERSION`.
#
# However it is reached, the version must be in `KNOWN_VERSIONS`. The
# branching lives in //toolchain:version_resolution.bzl so it is unit-testable
# without a module graph; this file collects the tags and owns the `fail()`.

# `reproducible` is shared by rules_tofu's repository rules in `//tf` and
# `//toolchain` and is not public API.
# buildifier: disable=bzl-visibility
load("//tf/private:repo_metadata.bzl", "reproducible")
load("//toolchain:version_resolution.bzl", "resolve_version")
load("//toolchain:versions.bzl", "DEFAULT_VERSION", "KNOWN_VERSIONS", "PLATFORMS")

# ---- Per-platform download repository rule -----------------------------------

def _tofu_download_impl(repository_ctx):
    version = repository_ctx.attr.version
    platform_key = repository_ctx.attr.platform_key
    sha256 = repository_ctx.attr.sha256
    exe_suffix = repository_ctx.attr.exe_suffix

    # OpenTofu release asset URL pattern. Asset name uses os_arch (e.g.
    # `tofu_1.12.0_linux_amd64.zip`); our platform_key is already in that form.
    url = "https://github.com/opentofu/opentofu/releases/download/v{v}/tofu_{v}_{p}.zip".format(
        v = version,
        p = platform_key,
    )

    repository_ctx.download_and_extract(
        url = url,
        sha256 = sha256,
        type = "zip",
    )

    binary_name = "tofu" + exe_suffix
    if not repository_ctx.path(binary_name).exists:
        fail("OpenTofu archive did not contain expected binary `{}` (url={})".format(
            binary_name,
            url,
        ))

    repository_ctx.file(
        "BUILD.bazel",
        content = """\
load("@rules_tofu//toolchain:toolchain.bzl", "opentofu_toolchain")

package(default_visibility = ["//visibility:public"])

exports_files(["{binary}"])

opentofu_toolchain(
    name = "toolchain_impl",
    binary = "{binary}",
    version = "{version}",
)
""".format(binary = binary_name, version = version),
        executable = False,
    )

    # The zip was checked against `sha256`, so the attributes determine the
    # contents.
    return reproducible(repository_ctx)

_tofu_download = repository_rule(
    implementation = _tofu_download_impl,
    attrs = {
        "version": attr.string(mandatory = True),
        "platform_key": attr.string(mandatory = True),
        "sha256": attr.string(mandatory = True),
        "exe_suffix": attr.string(default = ""),
    },
)

# ---- Hub repository that aggregates per-platform toolchain() entries ---------

def _tofu_hub_impl(repository_ctx):
    repository_ctx.file("WORKSPACE", "")
    lines = [
        "load(\"@bazel_skylib//:bzl_library.bzl\", \"bzl_library\")",
        "",
        "package(default_visibility = [\"//visibility:public\"])",
        "",
        "exports_files([\"binaries.bzl\", \"version\"])",
        "",
        "bzl_library(",
        "    name = \"binaries\",",
        "    srcs = [\"binaries.bzl\"],",
        ")",
        "",
    ]

    # tofu runs only on the execution platform across validation, launchers,
    # tests and pin, and rules select provider packages for that platform
    # too. Set exec_compatible_with alone: setting target_compatible_with makes
    # tf_* targets fail toolchain resolution when --platforms differs from the
    # host (issue #105).
    for platform_key, os_constraint, cpu_constraint, _ in PLATFORMS:
        lines.extend([
            "toolchain(",
            "    name = \"{}_toolchain\",".format(platform_key),
            "    toolchain = \"@tofu_{}//:toolchain_impl\",".format(platform_key),
            "    toolchain_type = \"@rules_tofu//toolchain:toolchain_type\",",
            "    exec_compatible_with = [",
            "        \"{}\",".format(os_constraint),
            "        \"{}\",".format(cpu_constraint),
            "    ],",
            ")",
            "",
        ])
    repository_ctx.file("BUILD.bazel", "\n".join(lines), executable = False)

    # Exposed for repository rules, which run on the host and cannot resolve
    # toolchains, such as `_tf_module_repo` in //tf/modules:extensions.bzl.
    # Label() resolves in this hub's repo mapping, where the per-platform
    # repositories are visible. `binaries.bzl` omits the version so loading it
    # fetches no binary and a `tofu.version` change does not alter the `.bzl`
    # digest that `_tf_module_files` depends on. Watch `version` instead to
    # re-run local scans on a version change.
    binaries = ["TOFU_BINARIES = {"]
    for platform_key, _, _, exe_suffix in PLATFORMS:
        binaries.append("    \"{key}\": Label(\"@tofu_{key}//:tofu{exe}\"),".format(key = platform_key, exe = exe_suffix))
    binaries.extend(["}", ""])
    repository_ctx.file("binaries.bzl", "\n".join(binaries), executable = False)
    repository_ctx.file("version", repository_ctx.attr.version + "\n", executable = False)

_tofu_hub = repository_rule(
    implementation = _tofu_hub_impl,
    attrs = {"version": attr.string(mandatory = True)},
)

# ---- Module extension --------------------------------------------------------

_version_tag = tag_class(
    doc = "Select the OpenTofu version for the build.",
    attrs = {
        "version": attr.string(
            doc = "OpenTofu version string, 1.12 or later, e.g. `\"1.12.0\"`. Must appear in " +
                  "`KNOWN_VERSIONS` in " +
                  "[toolchain/versions.bzl](https://github.com/benbirt/rules_tofu/blob/main/toolchain/versions.bzl).",
            mandatory = True,
        ),
    },
)

def _tofu_extension_impl(module_ctx):
    requests = []
    for mod in module_ctx.modules:
        for tag in mod.tags.version:
            requests.append(struct(
                version = tag.version,
                is_root = mod.is_root,
                module_name = mod.name,
            ))

    resolved = resolve_version(requests, DEFAULT_VERSION)
    if resolved.error:
        fail(resolved.error)
    version = resolved.version

    if version not in KNOWN_VERSIONS:
        fail(
            "Unknown OpenTofu version `{}`. Known versions: {}. ".format(
                version,
                sorted(KNOWN_VERSIONS.keys()),
            ) + "Add it to //toolchain:versions.bzl to use a new version.",
        )

    shas = KNOWN_VERSIONS[version]
    for platform_key, _, _, exe_suffix in PLATFORMS:
        if platform_key not in shas:
            fail("No SHA256 recorded for {} at OpenTofu {}".format(platform_key, version))
        _tofu_download(
            name = "tofu_" + platform_key,
            version = version,
            platform_key = platform_key,
            sha256 = shas[platform_key],
            exe_suffix = exe_suffix,
        )

    _tofu_hub(name = "tofu_toolchains", version = version)

    # The hub is the only repo a downstream `use_repo`s; the per-platform
    # `tofu_<platform>` repos are an implementation detail referenced by the
    # hub's `toolchain()` entries and `binaries.bzl`, and must stay off the
    # root's direct-dep list. `reproducible = True`: the repos are a pure
    # function of the module graph and the sha256 table in
    # //toolchain:versions.bzl, so a lockfile copy of them would pin nothing
    # the source does not already.
    hub = ["tofu_toolchains"]
    non_dev = module_ctx.root_module_has_non_dev_dependency
    return module_ctx.extension_metadata(
        root_module_direct_deps = hub if non_dev else [],
        root_module_direct_dev_deps = [] if non_dev else hub,
        reproducible = True,
    )

tofu = module_extension(
    doc = """Downloads OpenTofu releases and exposes `@tofu_toolchains`.

One OpenTofu version serves the whole build. A single `tofu.version` tag in the
root module wins over dependency requests, and declaring more than one in the
root module is an error. Without a root tag, dependencies that tag a version
must all name the same one; with no tags, the default in `toolchain/versions.bzl`
is used.

`rules_tofu` already registers `@tofu_toolchains//:all`, so a consumer module
needs `use_extension` and `use_repo(tofu, "tofu_toolchains")` only when calling
`tofu.version`. To use a custom binary instead, register an `opentofu_toolchain`
in the root module; see
[The `tofu` binary](https://github.com/benbirt/rules_tofu#the-tofu-binary).
""",
    implementation = _tofu_extension_impl,
    tag_classes = {"version": _version_tag},
)
