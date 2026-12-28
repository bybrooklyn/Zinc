// One question, the answer as it comes.
//   cc chat.c -I<zinc>/include -L<zinc>/lib -lzinc -o chat && ./chat "why is the sky blue?" [MODEL_DIR]
#include <stdio.h>
#include <zinc.h>

static int on_event(void *user, const zinc_event *ev) {
    (void)user;
    if (ev->type == ZINC_EVENT_TEXT) fputs(ev->text, stdout);
    if (ev->type == ZINC_EVENT_TOOL_CALL) printf("\n[tool %s %s]", ev->tool_name, ev->tool_arguments);
    fflush(stdout);
    return 0; // nonzero stops the reply
}

static void on_log(void *user, const char *line) {
    (void)user;
    fprintf(stderr, "%s\n", line);
}

// JSON-escape `s` into `to`.
static void quote(const char *s, char *to, size_t cap) {
    size_t n = 0;
    for (; *s && n + 7 < cap; s++) {
        unsigned char c = (unsigned char)*s;
        if (c == '"' || c == '\\') to[n++] = '\\', to[n++] = (char)c;
        else if (c < 0x20) n += (size_t)snprintf(to + n, cap - n, "\\u%04x", c);
        else to[n++] = (char)c;
    }
    to[n] = 0;
}

int main(int argc, char **argv) {
    zinc_options options;
    zinc_engine *engine;
    zinc_options_init(&options, sizeof options);
    options.model_dir = argc > 2 ? argv[2] : NULL;
    options.log = on_log;
    if (zinc_open(&options, &engine) != ZINC_OK) {
        fprintf(stderr, "cannot open: %s\n", zinc_last_error(NULL));
        return 1;
    }
    static char question[8192], messages[9000];
    quote(argc > 1 ? argv[1] : "Say hello.", question, sizeof question);
    snprintf(messages, sizeof messages, "[{\"role\":\"user\",\"content\":\"%s\"}]", question);
    zinc_params params;
    zinc_params_init(&params, sizeof params);
    params.max_tokens = 512;
    int status = zinc_chat(engine, messages, &params, on_event, NULL, NULL);
    if (status != ZINC_OK) fprintf(stderr, "\nfailed: %s\n", zinc_last_error(engine));
    putchar('\n');
    zinc_close(engine);
    return status != ZINC_OK;
}
