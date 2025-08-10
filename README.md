# ztsc - TypeScript Pre-Compiler

> ⚠️ **CONCEPT PROJECT - NOT PRODUCTION READY**  
> This is an experimental proof-of-concept project exploring compile-time metaprogramming for TypeScript. It was built as a learning exercise and is not intended for production use.

A Zig-based TypeScript pre-compiler that adds compile-time evaluation capabilities to TypeScript through `comptime` blocks and `inline` functions.

ztsc transforms TypeScript code by evaluating expressions at compile-time using Bun/Node.js, then generates optimized TypeScript output.

### Supported Transformations

#### 1. Comptime Blocks
Execute code at compile-time and replace with the result:

```typescript
// Input
const magicNumber = comptime { 22 + 20 };
const config = comptime {
    return {
        version: "1.0.0",
        buildTime: new Date().toISOString(),
        features: ["async", "workers"]
    };
};

// Output
const magicNumber = 42;
const config = {"version":"1.0.0","buildTime":"2025-08-10T04:47:32.933Z","features":["async","workers"]};
```

#### 2. Comptime Enums from JSON Data
Generate TypeScript enums from external data files:

```typescript
// data.json
{
  "errors": ["NOT_FOUND", "SERVER_ERROR", "VALIDATION_ERROR"],
  "statusCodes": [
    { "name": "OK", "code": 200 },
    { "name": "BAD_REQUEST", "code": 400 }
  ]
}

// Input
enum ErrorCodes comptime {
    const fs = require('fs');
    const data = JSON.parse(fs.readFileSync('./src/data.json', 'utf8'));
    return data.errors.map((error, index) => `${error} = ${index}`).join(',\n    ');
}

// Output
enum ErrorCodes {
    NOT_FOUND = 0,
    SERVER_ERROR = 1,
    VALIDATION_ERROR = 2
}
```

#### 3. Comptime Type Generation
Create union types from data:

```typescript
// Input
type ApiEndpoint = comptime {
    const fs = require('fs');
    const data = JSON.parse(fs.readFileSync('./src/data.json', 'utf8'));
    return data.apiEndpoints.map(endpoint => `"${endpoint}"`).join(' | ');
};

// Output
type ApiEndpoint = "/api/users" | "/api/posts" | "/api/comments";
```

#### 4. Comptime Conditionals
Branch at compile-time based on environment:

```typescript
// Input
comptime if (process.env.NODE_ENV === "development") {
    console.log("Debug mode enabled");
} else {
    console.log("Production build");
}

// Output (in development)
console.log("Debug mode enabled");
```

#### 5. Inline Functions
Replace function calls with computed values when arguments are compile-time constants:

```typescript
// Input
inline function multiply(a: number, b: number): number {
    return a * b;
}

const result1 = multiply(5, 10);  // Compile-time constants
const x = getUserInput();
const result2 = multiply(x, 3);   // Runtime values

// Output
function multiply(a: number, b: number): number {
    return a * b;
}

const result1 = 50;              // Compile-time evaluation: 5 * 10
const x = getUserInput();
const result2 = x * 3;           // Inlined: function body with substitution
```

#### 6. Array Processing
Complex compile-time data transformations:

```typescript
// Input
const processedNumbers = comptime {
    const arr = [1, 2, 3, 4, 5];
    return arr.map(x => x * 2).filter(x => x > 4);
};

// Output
const processedNumbers = [6, 8, 10];
```

## Usage

### Prerequisites
- Zig (master branch)
- Bun or Node.js (for comptime evaluation)
- TypeScript compiler
- Git (for submodules)

### Building from Source

1. Clone the repository with submodules:
```bash
git clone --recursive https://github.com/yourusername/ztsc.git
cd ztsc
```

Or if you already cloned without submodules:
```bash
git submodule update --init --recursive
```

2. Build the project:
```bash
zig build
```

### Running the Pre-Compiler
```bash
# Basic usage
./zig-out/bin/ztsc <source_directory>

# With custom output directory  
./zig-out/bin/ztsc <source_directory> --out-dir <output_directory>

# Example
./zig-out/bin/ztsc test-bed/src --out-dir test-bed
```

### Integration with npm
Add to your `package.json`:

```json
{
  "scripts": {
    "prebuild": "ztsc src --out-dir .",
    "build": "tsc -p tsconfig.predist.json",
    "start": "node dist/index.js"
  }
}
```

Create `tsconfig.predist.json` to compile from the `predist` folder:

```json
{
  "compilerOptions": {
    "outDir": "./dist",
    "rootDir": "./predist"
  },
  "include": ["predist/**/*"],
  "exclude": ["node_modules", "dist"]
}
```

Then run:
```bash
npm install    # installs typescript/tsc
npm run build  # Runs pretsc → tsc pipeline
npm start      # Execute the compiled output
```

## How It Works

1. **Parse TypeScript**: ZTSC scans your TypeScript files for comptime constructs
2. **Extract Code**: Comptime blocks are extracted and prepared for evaluation
3. **Execute with Bun/Node**: JavaScript/TypeScript code runs in a real runtime environment
4. **Transform Output**: Results replace the original comptime constructs
5. **Generate Clean TypeScript**: Output is valid TypeScript ready for the regular compiler

## Dependencies

ZTSC uses the following dependencies as git submodules:
- [tree-sitter](https://github.com/tree-sitter/tree-sitter): Incremental parsing library
- [tree-sitter-typescript](https://github.com/tree-sitter/tree-sitter-typescript): TypeScript grammar for tree-sitter
