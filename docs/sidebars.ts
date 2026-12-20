import type {SidebarsConfig} from '@docusaurus/plugin-content-docs';

// This runs in Node.js - Don't use client-side code here (browser APIs, JSX...)

/**
 * The ServiceRadar documentation sidebar is organized into task-based sections
 * so new and experienced users can find what they need quickly.
 *
 * The items live in sidebars.json so the release docs bundle (//docs:docs_bundle)
 * reads the same navigation as the site without running Node. Edit them there.
 */
import sidebarItems from './sidebars.json';

const sidebars: SidebarsConfig = sidebarItems as SidebarsConfig;

export default sidebars;
