import { Point, addPoints } from './point';

// Basic comptime block - point addition
const point1: Point = { x: 3, y: 4 };
const point2: Point = { x: 5, y: 6 };
const result = comptime {addPoints(point1, point2);} 

// Comptime expression - simple arithmetic
const magicNumber = comptime { 22 + 20 };

// Comptime block - build configuration
const config = comptime {
    return {
        version: "1.0.0",
        buildTime: new Date().toISOString(),
        features: ["points", "math"]
    };
};

// Comptime conditional based on environment
comptime if (process.env.NODE_ENV === "development") {
    console.log("Running in development mode");
} else {
    console.log("Running in production mode");
}

// Display results
console.log(`Point 1: (${point1.x}, ${point1.y})`);
console.log(`Point 2: (${point2.x}, ${point2.y})`);
console.log(`Sum: (${result.x}, ${result.y})`);
console.log(`Magic Number: ${magicNumber}`);
console.log(`Build Config:`, config);

// Comptime array processing
const numbers = comptime {
    const arr = [1, 2, 3, 4, 5];
    return arr.map(x => x * 2).filter(x => x > 4);
};

console.log(`Processed numbers:`, numbers);

// Inline function definition
inline function multiply(a: number, b: number): number {
    return a * b;
}

// Inline function calls - these should be replaced with computed values
const result1 = multiply(5, 10);  // Should become 50
const x = 7;
const result2 = multiply(x, 3);   // Should remain as function call (runtime value)
const result3 = multiply(2, 8);   // Should become 16

console.log(`Inline results: ${result1}, ${result2}, ${result3}`);

// Comptime enum generation from JSON data
enum ErrorCodes comptime {
    const fs = require('fs');
    const data = JSON.parse(fs.readFileSync('./src/data.json', 'utf8'));
    
    return data.errors.map((error, index) => `${error} = ${index}`).join(',\n    ');
}

// Comptime API endpoints type generation
type ApiEndpoint = comptime {
    const fs = require('fs');
    const data = JSON.parse(fs.readFileSync('./src/data.json', 'utf8'));
    
    return data.apiEndpoints.map(endpoint => `"${endpoint}"`).join(' | ');
};

// Comptime status codes enum generation
enum StatusCodes comptime {
    const fs = require('fs');
    const data = JSON.parse(fs.readFileSync('./src/data.json', 'utf8'));
    
    return data.statusCodes.map(item => `${item.name} = ${item.code}`).join(',\n    ');
}

console.log('Error Codes:', ErrorCodes);
console.log('Status Codes:', StatusCodes);

// Use the generated types
function handleError(errorCode: keyof typeof ErrorCodes) {
    console.log(`Handling error: ${errorCode} (${ErrorCodes[errorCode]})`);
}
