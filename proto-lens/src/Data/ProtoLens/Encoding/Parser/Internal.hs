{-# LANGUAGE CPP #-}
{-# LANGUAGE LambdaCase #-}
-- | Definition of the parsing monad, plus internal
-- unsafe functions.
module Data.ProtoLens.Encoding.Parser.Internal
    ( Parser(..)
    , ParseResult(..)
    , remainingRecursionDepth
    ) where

import Control.Monad (ap)
import qualified Control.Monad.Fail as Fail
import Data.Word (Word8)
import Foreign.Ptr

-- | A monad for parsing an input buffer.
newtype Parser a = Parser
    { unParser :: Ptr Word8 -- End position of the input
               -> Ptr Word8 -- Current position in the input
               -> Int       -- Remaining recursion depth budget
               -> IO (ParseResult a)
    }

data ParseResult a
    = ParseSuccess
        { _newPos :: !(Ptr Word8) -- ^ New position in the input
        , unParserResult :: a
        }
    | ParseFailure String

instance Functor ParseResult where
    fmap f (ParseSuccess p x) = ParseSuccess p (f x)
    fmap _ (ParseFailure s) = ParseFailure s

instance Functor Parser where
    fmap f (Parser g) = Parser $ \end cur remDepth ->
        fmap f <$> g end cur remDepth

instance Applicative Parser where
    pure x = Parser $ \_ cur _ -> return $ ParseSuccess cur x
    (<*>) = ap

instance Monad Parser where
#if !MIN_VERSION_base(4,13,0)
    fail = Fail.fail
#endif
    return = pure
    Parser f >>= g = Parser $ \end pos remDepth -> f end pos remDepth >>= \case
        ParseSuccess pos' x -> unParser (g x) end pos' remDepth
        ParseFailure s -> return $ ParseFailure s

instance Fail.MonadFail Parser where
    fail s = Parser $ \_ _ _ -> return $ ParseFailure s

-- | Returns the remaining recursion depth budget.
remainingRecursionDepth :: Parser Int
remainingRecursionDepth = Parser $ \_ pos remDepth ->
    return $ ParseSuccess pos remDepth
