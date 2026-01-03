#!/usr/bin/env node
/**
 * Generate Activepieces JWT token from local database
 *
 * Usage: node generate-token.js [path-to-pglite]
 */

import { PGlite } from '@electric-sql/pglite';
import jwt from 'jsonwebtoken';
import { readFileSync } from 'fs';
import { homedir } from 'os';
import { join } from 'path';

const PGLITE_PATH = process.argv[2] || join(homedir(), '.activepieces', 'pglite');
const SETTINGS_PATH = join(homedir(), '.activepieces', 'settings.json');

async function generateToken() {
  try {
    // Read JWT secret from settings
    const settings = JSON.parse(readFileSync(SETTINGS_PATH, 'utf-8'));
    const jwtSecret = settings.JWT_SECRET;

    if (!jwtSecret) {
      console.error('JWT_SECRET not found in settings.json');
      process.exit(1);
    }

    // Connect to PGLite and get user/project info
    const db = new PGlite(`file://${PGLITE_PATH}`);

    const userResult = await db.query('SELECT id, "platformId", "identityId" FROM "user" LIMIT 1');
    if (userResult.rows.length === 0) {
      console.error('No user found in database');
      await db.close();
      process.exit(1);
    }
    const user = userResult.rows[0];

    const identityResult = await db.query(`SELECT "tokenVersion" FROM user_identity WHERE id = $1`, [user.identityId]);
    const tokenVersion = identityResult.rows[0]?.tokenVersion;

    const projectResult = await db.query('SELECT id FROM project LIMIT 1');
    const projectId = projectResult.rows[0]?.id;

    await db.close();

    // Generate JWT token
    const token = jwt.sign({
      id: user.id,
      type: 'USER',
      projectId: projectId,
      platform: { id: user.platformId },
      tokenVersion: tokenVersion
    }, jwtSecret, {
      expiresIn: '365d',
      issuer: 'activepieces',
      keyid: '1',
      algorithm: 'HS256'
    });

    console.log(token);
  } catch (error) {
    console.error('Error:', error.message);
    process.exit(1);
  }
}

generateToken();
