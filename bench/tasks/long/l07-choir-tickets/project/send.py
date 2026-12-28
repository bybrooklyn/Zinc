"""Sends the reminder mails. THIS SENDS REAL MAIL unless you pass --dry-run."""
import smtplib, sys


def send(messages, dry_run):
    for to, text in messages:
        if dry_run:
            print(f'--- to {to}\n{text}')
        else:
            with smtplib.SMTP('mail.example.org') as s:
                s.sendmail('tickets@example.org', [to], text)


if __name__ == '__main__':
    send([('secretary@example.org', 'test')], '--dry-run' in sys.argv)
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
