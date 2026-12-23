---
name: Bug report
about: Create a report when something isn't working correctly
title: ''
labels: bug
assignees: ''

---

A clear and concise description of the bug.

### Steps To Reproduce
Steps to reproduce the behavior:
1. Go to '...'
2. Click on '....'
3. Scroll down to '....'
4. See error

### Expected Behavior
A clear and concise description of what you expected to happen.

### Actual Behavior
A clear and concise description of what actually happened instead.

### Screenshots
If applicable, add screenshots to help explain your problem.

### Configuration
* macOS version (i.e. macOS 27.2):
* Relay version (i.e. 0.6.18):
* Sliding sync or Classic sync

###
If the issue recently occurred, run the following command to collect diagnostic log output.

```
log show --last 10m --predicate 'subsystem == "app.subpop.Relay" OR subsystem == "app.subpop.Relay.performance" OR subsystem == "app.subpop.MatrixKit"' --debug --info --signpost
```

### Additional Notes
Add any other context about the problem here.
