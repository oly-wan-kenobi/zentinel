# Config Spec

The smallest config names the project:

```toml
[project]
name = "example"
```

## Test Commands

```toml config
[project]
name = "example"

[test]
commands = ["zig build test"]
```
