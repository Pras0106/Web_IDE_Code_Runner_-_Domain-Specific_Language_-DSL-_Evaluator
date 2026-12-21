export const DSL_LANGUAGE_ID = "racket-dsl";

const KEYWORDS = [
  "if",
  "cond",
  "case",
  "when",
  "unless",
  "and",
  "or",
  "not",
  "let",
  "let*",
  "begin",
  "quote",
  "else",
];

const BUILTINS = [
  "sum",
  "avg",
  "min",
  "max",
  "pct",
  "pct-of",
  "discount",
  "tax",
  "round-to",
  "round",
  "floor",
  "ceiling",
  "ceil",
  "abs",
  "sqrt",
  "expt",
  "pow",
  "mod",
  "modulo",
  "quotient",
  "clamp",
  "between?",
  "equal?",
  "null?",
  "number?",
  "string?",
  "boolean?",
  "list?",
  "empty?",
  "list",
  "count",
  "len",
  "length",
  "first",
  "last",
  "nth",
  "member?",
  "contains?",
  "str",
  "string-append",
  "string-length",
  "upper",
  "lower",
  "trim",
  "starts-with?",
  "ends-with?",
  "get",
  "get-in",
  "has-key?",
  "obj",
];

const CONSTANTS = ["true", "false", "null", "nil", "#t", "#f"];

export function registerRacketDSL(monaco) {
  if (monaco.languages.getLanguages().some((l) => l.id === DSL_LANGUAGE_ID)) {
    return;
  }

  monaco.languages.register({
    id: DSL_LANGUAGE_ID,
    extensions: [".rkt", ".rule.rkt", ".dsl"],
    aliases: ["Racket DSL", "DSL Rule"],
  });

  monaco.languages.setLanguageConfiguration(DSL_LANGUAGE_ID, {
    comments: {
      lineComment: ";",
    },
    brackets: [
      ["(", ")"],
      ["[", "]"],
      ["{", "}"],
    ],
    autoClosingPairs: [
      { open: "(", close: ")" },
      { open: "[", close: "]" },
      { open: "{", close: "}" },
      { open: '"', close: '"', notIn: ["string"] },
    ],
    surroundingPairs: [
      { open: "(", close: ")" },
      { open: "[", close: "]" },
      { open: "{", close: "}" },
      { open: '"', close: '"' },
    ],
  });

  monaco.languages.setMonarchTokensProvider(DSL_LANGUAGE_ID, {
    keywords: KEYWORDS,
    builtins: BUILTINS,
    constants: CONSTANTS,

    tokenizer: {
      root: [
        // Line comments
        [/;.*$/, "comment"],

        // Strings
        [/"([^"\\]|\\.)*"/, "string"],

        // Boolean literals
        [/#[tf]\b/, "constant"],

        // Numbers
        [/-?\d+(\.\d+)?/, "number"],

        // Dotted context paths (e.g., customer.tier, order.items)
        [/[a-zA-Z_][a-zA-Z0-9_-]*(\.[a-zA-Z_][a-zA-Z0-9_-]*)+/, "variable.other"],

        // Identifiers, keywords, builtins
        [
          /[a-zA-Z_+\-*/<>=!?][a-zA-Z0-9_+\-*/<>=!?]*/,
          {
            cases: {
              "@keywords": "keyword",
              "@builtins": "support.function",
              "@constants": "constant",
              "@default": "identifier",
            },
          },
        ],

        // Delimiters
        [/[()[\]{}]/, "@brackets"],
        [/\s+/, "white"],
      ],
    },
  });

  monaco.languages.registerCompletionItemProvider(DSL_LANGUAGE_ID, {
    provideCompletionItems: (model, position) => {
      const word = model.getWordUntilPosition(position);
      const range = {
        startLineNumber: position.lineNumber,
        endLineNumber: position.lineNumber,
        startColumn: word.startColumn,
        endColumn: word.endColumn,
      };

      const suggestions = [
        ...KEYWORDS.map((k) => ({
          label: k,
          kind: monaco.languages.CompletionItemKind.Keyword,
          insertText: k,
          range,
        })),
        ...BUILTINS.map((fn) => ({
          label: fn,
          kind: monaco.languages.CompletionItemKind.Function,
          insertText: fn,
          range,
        })),
        ...CONSTANTS.map((c) => ({
          label: c,
          kind: monaco.languages.CompletionItemKind.Constant,
          insertText: c,
          range,
        })),
      ];

      return { suggestions };
    },
  });
}
