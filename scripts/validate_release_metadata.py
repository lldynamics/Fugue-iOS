"""Offline archive preflight for the two public contact fields used by AppCompliance."""
import os
import plistlib
import re
import sys
from pathlib import Path
from urllib.parse import urlsplit


def public_domain(value):
    if not value:
        return False
    try:
        domain = value.rstrip(".").encode("idna").decode("ascii").lower()
    except UnicodeError:
        return False
    labels = domain.split(".")
    if len(labels) < 2 or len(domain) > 253 or not re.fullmatch(r"[a-z][a-z0-9-]*", labels[-1]):
        return False
    placeholders = ("example.com", "example.net", "example.org", "example", "invalid",
                    "test", "localhost", "local", "internal", "yourdomain.com")
    return (all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label) for label in labels)
            and not any(domain == h or domain.endswith("." + h) for h in placeholders))


def ready(raw, is_url):
    value = (raw or "").strip()
    if not value or any(c.isspace() or ord(c) < 32 or c in '<>\\$【】' for c in value):
        return False
    if is_url:
        try:
            uri = urlsplit(value)
            _ = uri.port  # reject invalid port syntax
            return (uri.scheme == "https" and uri.username is None and uri.password is None
                    and public_domain(uri.hostname))
        except ValueError:
            return False
    local, _, domain = value.rpartition("@")
    return (bool(re.fullmatch(r"[A-Za-z0-9!#%&'*+/=?^_\x60{|}~-]+(?:\.[A-Za-z0-9!#%&'*+/=?^_\x60{|}~-]+)*", local))
            and public_domain(domain))


def check(settings, template):
    errors = []
    for key, plist_key, kind, expected in [
        ("IOSBOX_PRIVACY_URL", "IOSBoxPrivacyPolicyURL", True, "public HTTPS privacy policy URL"),
        ("IOSBOX_SUPPORT_EMAIL", "IOSBoxSupportEmail", False, "public support email address"),
    ]:
        if template.get(plist_key) != "$(" + key + ")":
            errors.append(f"{plist_key} must reference {key} in the app Info.plist template.")
        if not ready(settings.get(key), kind):
            errors.append(f"Set {key} to a confirmed {expected} in the iOSBox Release build settings.")
    return errors


if __name__ == "__main__":
    # Both script and template are declared Xcode inputs. No URL or mailbox is contacted.
    template_path = Path(sys.argv[1]) if len(sys.argv) == 2 else Path(__file__).resolve().parents[1] / "Config/Info.plist"
    with template_path.open("rb") as f:
        errors = check(os.environ, plistlib.load(f))
    for error in errors:
        print("error: " + error, file=sys.stderr)
    sys.exit(bool(errors))
