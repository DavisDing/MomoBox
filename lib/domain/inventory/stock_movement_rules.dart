/// A discard of an exhausted batch records a status change without a stock delta.
bool isValidStockMovement(String type, int quantity) => switch (type) {
  'intake' || 'restock' => quantity > 0,
  'consume' => quantity < 0,
  'discard' => quantity <= 0,
  'adjust' || 'adjustment' => quantity != 0,
  _ => false,
};
