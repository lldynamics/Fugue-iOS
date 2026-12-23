# Local ZIPFoundation maintenance

This directory vendors ZIPFoundation 0.9.20, revision
`22787ffb59de99e5dc1fbfe80b19c97a904ad48d`, under the included MIT license.
The app uses this local copy so the following changes can be maintained and
reviewed together with its ZIP preflight:

- Bound seeks and integer conversions, handle short reads and overflow safely.
- Reject incomplete or non-progressing compression streams.
- Select an end record whose comment actually reaches the end of the file.
- Preserve valid zero values from ZIP64 extra fields.
- Limit stored symlink targets to 16 KiB and check UTF-8 path and directory lengths.
- Check file metadata calls, normalize repeated separators and initialize compression state.
- Read single-disk ZIP64 records at their declared offset and validate their length.

Recheck these changes and the ZIP regression tests when updating ZIPFoundation.
