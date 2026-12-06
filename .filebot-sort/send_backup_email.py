#!/usr/bin/env python3
import smtplib
import sys
from email.message import EmailMessage


def main() -> int:
    if len(sys.argv) != 7:
        print(
            "Usage: send_backup_email.py <recipient> <vault_path> <preview_path> <hostname> <smtp_user> <smtp_pass>",
            file=sys.stderr,
        )
        return 1

    recipient, vault_path, preview_path, hostname, smtp_user, smtp_pass = sys.argv[1:7]

    msg = EmailMessage()
    msg["Subject"] = f"[Backup] FileBot AMC Config Vault ({hostname})"
    msg["From"] = smtp_user
    msg["To"] = recipient
    msg.set_content(
        f"Attached are two backup components for {hostname}:\n\n"
        "1) config-view.txt — Human-readable parameters with masked credentials.\n"
        "2) config.env.gpg — Password-encrypted raw configuration vault for single-file disaster recovery."
    )

    for filepath in (vault_path, preview_path):
        with open(filepath, "rb") as f:
            file_data = f.read()
            file_name = filepath.split("/")[-1]
        msg.add_attachment(file_data, maintype="application", subtype="octet-stream", filename=file_name)

    try:
        with smtplib.SMTP("smtp.gmail.com", 587) as server:
            server.starttls()
            server.login(smtp_user, smtp_pass)
            server.send_message(msg)
        print("SUCCESS")
        return 0
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
