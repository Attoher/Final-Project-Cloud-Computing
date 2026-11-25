-- example 3: the website's table, loaded once when the database is created
CREATE TABLE IF NOT EXISTS messages (
    id      INT AUTO_INCREMENT PRIMARY KEY,
    author  VARCHAR(40)  NOT NULL,
    text    VARCHAR(200) NOT NULL,
    created TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP
);

INSERT INTO messages (author, text) VALUES
    ('db1', 'This row was loaded when the database was created.'),
    ('db1', 'Add a message below, then find it in phpMyAdmin: demo > messages.');
