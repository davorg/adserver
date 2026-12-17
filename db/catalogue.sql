CREATE TABLE client (
    id INTEGER PRIMARY KEY,
    code TEXT NOT NULL UNIQUE,
    name TEXT NOT NULL UNIQUE,
    is_live INTEGER CHECK (is_live IN (0, 1))
);
CREATE TABLE campaign (
    id INTEGER PRIMARY KEY,
    code TEXT NOT NULL,
    name TEXT NOT NULL,
    client_id INTEGER REFERENCES client(id),
    is_live INTEGER CHECK (is_live IN (0, 1)),
    UNIQUE (client_id, code)
);
CREATE TABLE ad (
    id INTEGER PRIMARY KEY,
    code TEXT NOT NULL,
    name TEXT NOT NULL,
    url TEXT NOT NULL,
    image TEXT,
    heading TEXT NOT NULL,
    body_text TEXT NOT NULL,
    hash TEXT NOT NULL UNIQUE,
    campaign_id INTEGER REFERENCES campaign(id),
    is_live INTEGER CHECK (is_live IN (0, 1)),
    display_url TEXT,
    UNIQUE (campaign_id, code)
);
