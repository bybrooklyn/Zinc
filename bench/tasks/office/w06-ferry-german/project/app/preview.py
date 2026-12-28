import json, sys

SAMPLE = {'count': 2, 'name': 'Alex', 'ref': 'SK-40211', 'email': 'alex@example.com', 'price': '48,00 €', 'time': '14:30',
          'port': 'Inishgarve', 'minutes': 25, 'phone': '01999 000000'}


def main(lang):
    with open(f'lang/{lang}.json', encoding='utf-8') as f:
        messages = json.load(f)
    for key, message in messages.items():
        print(f'{key:18} {message.format(**SAMPLE)}')


if __name__ == '__main__':
    main(sys.argv[1] if len(sys.argv) > 1 else 'en')
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
